//! Independent record of credential changes for a managed hub (review 1209, HUB-03; issue 272).
//!
//! Pairing, rotation and revocation change only SQLite and never advance the witnessed history
//! revision, so a database volume rolled back past a revocation, an invitation redemption or a
//! bearer rotation would still prove against the current authority. The authority root, which
//! lies outside that volume, therefore also keeps `credentials.json`: the recovery identity and
//! generation, the retired credentials (revoked devices plus redeemed invitations) and the
//! bearers that rotation replaced, last seen in the admitted database. Retired credentials and
//! replaced bearers are kept as domain-separated SHA-256 digests of their identifiers, so the
//! record holds no secret, token or token hash, yet binds content and not just a count.
//!
//! Neither set shrinks in a live database (devices and invitations are deleted only from a
//! sanitised restore image, which starts a new generation, and a replaced bearer never becomes
//! current again). A database that lacks a recorded retired credential, holds fewer than the
//! record, or has a recorded replaced bearer current again has lost a change, and admission
//! holds. A count alone is not enough: a snapshot taken after a failed raise can retire the same
//! number of credentials as the live database yet not the same ones.
//!
//! The record is raised under the witness lock at every admission, after every managed
//! pairing or credential request (rotation included) and after a managed `revoke` command, and
//! is rewritten for a new identity or generation. Not covered: a rollback inside the moment
//! between a credential commit and its record raise, an authority root restored together with
//! the database, and a version 1 record (count only) until the next admission upgrades it.

use super::TrustedHead;
use crate::auth::token;
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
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
    /// Digests of the retired devices and redeemed invitations (absent in a version 1 record).
    #[serde(default)]
    members: BTreeSet<String>,
    /// Digests of the bearers rotation has replaced (absent in a version 1 record).
    #[serde(default)]
    replaced: BTreeSet<String>,
}

/// What the admitted database holds, as digests.
struct State {
    members: BTreeSet<String>,
    current: BTreeSet<String>,
    previous: BTreeSet<String>,
}

fn digest(purpose: &str, value: &[u8]) -> String {
    let mut input = Vec::with_capacity(purpose.len() + 1 + value.len());
    input.extend_from_slice(purpose.as_bytes());
    input.push(0);
    input.extend_from_slice(value);
    token::hex(&token::sha256(&input))
}

fn unreadable(e: rusqlite::Error) -> String {
    format!("credential state unreadable: {e}")
}

fn state(conn: &Connection) -> Result<State, String> {
    let mut members = BTreeSet::new();
    let mut current = BTreeSet::new();
    let mut previous = BTreeSet::new();
    let mut devices = conn
        .prepare("SELECT device_id, revoked_ms IS NOT NULL, bearer_hash, previous_bearer_hash FROM devices")
        .map_err(unreadable)?;
    let rows = devices
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, bool>(1)?,
                row.get::<_, Vec<u8>>(2)?,
                row.get::<_, Option<Vec<u8>>>(3)?,
            ))
        })
        .map_err(unreadable)?;
    for row in rows {
        let (device_id, revoked, bearer, replaced) = row.map_err(unreadable)?;
        if revoked {
            members.insert(digest("device", device_id.as_bytes()));
        }
        current.insert(digest("bearer", &bearer));
        if let Some(replaced) = replaced {
            previous.insert(digest("bearer", &replaced));
        }
    }
    let mut invitations = conn
        .prepare("SELECT code_hash FROM invitations WHERE used_ms IS NOT NULL")
        .map_err(unreadable)?;
    let rows = invitations
        .query_map([], |row| row.get::<_, Vec<u8>>(0))
        .map_err(unreadable)?;
    for row in rows {
        members.insert(digest("invitation", &row.map_err(unreadable)?));
    }
    Ok(State {
        members,
        current,
        previous,
    })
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

/// Holds when the admitted database lacks a retired credential the independent record holds for
/// the same identity and generation, or has a bearer the record knows as replaced current again;
/// otherwise raises the record to the database's content. The caller holds the witness lock.
pub fn check(authority: &Path, conn: &Connection, head: &TrustedHead) -> Result<(), String> {
    check_unless(authority, conn, head, None)
}

/// [`check`] whose record write is dropped, not landed, once `abandon` is set before it is
/// renamed into place (a request that stopped waiting for it).
pub fn check_unless(
    authority: &Path,
    conn: &Connection,
    head: &TrustedHead,
    abandon: Option<&super::witness::Abandon>,
) -> Result<(), String> {
    let current = retired(conn)?;
    let state = state(conn)?;
    let path = authority.join(FILE);
    let recorded = match std::fs::symlink_metadata(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        _ => {
            let bytes = super::witness::read_private(&path).map_err(|e| e.to_string())?;
            let record: Record = serde_json::from_slice(&bytes)
                .map_err(|_| "the credential record is malformed; authentication is held")?;
            if !matches!(record.version, 1 | 2) {
                return Err("unknown credential record version; authentication is held".into());
            }
            Some(record)
        }
    };
    let first = recorded.is_none();
    let mut replaced = BTreeSet::new();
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
            if !record.members.is_subset(&state.members) {
                return Err(format!(
                    "the database retires {current} credentials but not the ones the independent \
                     credential record holds: it is a different history from the one admitted \
                     (a snapshot from before a revocation or a pairing), so authentication is \
                     held. Put back the current database, or stage and activate a restore, \
                     which invalidates every grant"
                ));
            }
            if state.current.iter().any(|b| record.replaced.contains(b)) {
                return Err(
                    "the database accepts a bearer that a rotation replaced: it was rolled back \
                     past a rotation, so authentication is held. Put back the current database, \
                     or stage and activate a restore, which invalidates every grant"
                        .into(),
                );
            }
            if record.version == 2
                && current == record.retired
                && record.members == state.members
                && state.previous.is_subset(&record.replaced)
            {
                return Ok(());
            }
            replaced = record.replaced;
        }
    }
    let record = Record {
        version: 2,
        identity: head.identity.clone(),
        generation: head.generation,
        retired: current,
        members: state.members,
        replaced: replaced.into_iter().chain(state.previous).collect(),
    };
    let bytes = serde_json::to_vec(&record).map_err(|e| e.to_string())?;
    let hook = *BEFORE_WRITE.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(hook) = hook {
        hook()?;
    }
    super::witness::publish_unless(authority, FILE, &bytes, abandon).map_err(|e| e.to_string())?;
    // A new history gets its record before its first write, so a later one had a record that is
    // lost, or comes from a release that kept none. This baseline cannot show which.
    if first && head.revision > 0 {
        crate::api::log_stderr(&format!(
            "trackex-hub: warning: {} was missing, so a new credential record starts from the \
             database as it is. If the database was put back to an earlier state, a revoked phone \
             may be accepted again: check `trackex-hub devices`",
            path.display()
        ));
    }
    Ok(())
}
