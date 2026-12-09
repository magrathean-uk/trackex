//! Independent record of credential retirements for a managed hub (review 1209, HUB-03).
//!
//! Pairing, rotation and revocation change only SQLite and never advance the witnessed history
//! revision, so a database volume rolled back past a revocation or an invitation redemption
//! still proves against the current authority. The authority root, which lies outside that
//! volume, therefore also keeps `credentials.json`: the recovery identity and generation and the
//! number of retired credentials (revoked devices plus redeemed invitations) last seen in the
//! admitted database. That count never falls in a live database (devices and invitations are
//! deleted only from a sanitised restore image, which starts a new generation), so a database
//! below the record has lost a revocation or a redemption, and admission holds. The record holds
//! no secret, token or token hash.
//!
//! The record is raised under the witness lock at every admission, after every managed
//! pairing or credential request and after a managed `revoke` command, and is rewritten for a new
//! identity or generation. Not covered: bearer rotation (a rollback revives the replaced bearer),
//! a rollback inside the moment between a credential commit and its record raise, and an
//! authority root restored together with the database.

use super::TrustedHead;
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::{Mutex, PoisonError};

/// File name in the authority root.
pub const FILE: &str = "credentials.json";

/// A test hook run just before the record is written; an error stands for a failed write.
#[doc(hidden)]
pub type WriteHook = fn() -> Result<(), String>;

/// The installed [`WriteHook`], if any.
#[doc(hidden)]
pub static BEFORE_WRITE: Mutex<Option<WriteHook>> = Mutex::new(None);

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    version: u32,
    identity: String,
    generation: u64,
    retired: i64,
}

/// Revoked devices plus redeemed invitations.
pub fn retired(conn: &Connection) -> Result<i64, String> {
    conn.query_row(
        "SELECT (SELECT count(*) FROM devices WHERE revoked_ms IS NOT NULL)
              + (SELECT count(*) FROM invitations WHERE used_ms IS NOT NULL)",
        [],
        |row| row.get(0),
    )
    .map_err(|e| format!("credential state unreadable: {e}"))
}

/// Holds when the admitted database has fewer retired credentials than the independent record
/// for the same identity and generation; otherwise raises the record to the database's count.
/// The caller holds the witness lock.
pub fn check(authority: &Path, conn: &Connection, head: &TrustedHead) -> Result<(), String> {
    let current = retired(conn)?;
    let path = authority.join(FILE);
    let recorded = match std::fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        _ => {
            let bytes = super::witness::read_private(&path).map_err(|e| e.to_string())?;
            let record: Record = serde_json::from_slice(&bytes)
                .map_err(|_| "the credential record is malformed; authentication is held")?;
            if record.version != 1 {
                return Err("unknown credential record version; authentication is held".into());
            }
            Some(record)
        }
    };
    if let Some(record) = recorded.filter(|r| r.identity == head.identity) {
        if record.generation > head.generation {
            return Err(format!(
                "the credential record is from generation {} but the authority is at generation \
                 {}; authentication is held",
                record.generation, head.generation
            ));
        }
        if record.generation == head.generation {
            if current < record.retired {
                return Err(format!(
                    "the database records {current} revoked devices and redeemed invitations but \
                     the independent credential record has {}: the database was rolled back past \
                     a revocation or a pairing, so authentication is held. Put back the current \
                     database, or stage and activate a restore, which invalidates every grant",
                    record.retired
                ));
            }
            if current == record.retired {
                return Ok(());
            }
        }
    }
    let record = Record {
        version: 1,
        identity: head.identity.clone(),
        generation: head.generation,
        retired: current,
    };
    let bytes = serde_json::to_vec(&record).map_err(|e| e.to_string())?;
    let hook = *BEFORE_WRITE.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(hook) = hook {
        hook()?;
    }
    super::witness::publish(authority, FILE, &bytes).map_err(|e| e.to_string())
}
