//! Paired devices, bearer lookup, rotation and revocation (interface 6).
//!
//! Only SHA-256 hashes of bearers and invitation codes are stored. Rotation also needs the
//! presented bearer to derive its successor. A bearer's expiry slides to
//! at most [`IDLE_LIFETIME_MS`] from its last use and never past [`MAX_LIFETIME_MS`] from
//! pairing; after a rotation the replaced bearer stays valid for [`GRACE_MS`], and only the
//! bearer replaced by the latest rotation has such a window. Until somebody presents the successor
//! (its reply may be lost), the replaced bearer may also ask for it again, and nothing else, up to
//! the expiry it had when it was replaced.

use std::fmt;
use std::io::Write;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

use crate::auth::token;

use super::StoreError;
use super::invitations::redeem_invitation;

const DAY_MS: i64 = 86_400_000;

/// A bearer's expiry slides to at most this long after its last use.
pub const IDLE_LIFETIME_MS: i64 = 30 * DAY_MS;
/// No bearer of a pairing outlives this, counted from pairing.
pub const MAX_LIFETIME_MS: i64 = 180 * DAY_MS;
/// How long the bearer replaced by a rotation stays valid.
pub const GRACE_MS: i64 = DAY_MS;
/// A use moves a bearer's stored expiry only when that gains at least this much (or reaches the
/// pairing maximum), so a burst of cached reads is not a burst of synchronous writes. A bearer
/// can therefore lapse up to this much before [`IDLE_LIFETIME_MS`] after its last use.
pub const SLIDE_STEP_MS: i64 = 3_600_000;

/// A device to create when its invitation is redeemed.
#[derive(Debug, Clone)]
pub struct NewDevice<'a> {
    pub device_id: &'a str,
    pub name: &'a str,
    pub bearer_hash: &'a [u8],
}

/// The bearer lifetime a new pairing gets at `now_ms`: `(expires_ms, max_expires_ms)`.
pub fn initial_lifetime(now_ms: i64) -> (i64, i64) {
    let max = now_ms.saturating_add(MAX_LIFETIME_MS);
    (now_ms.saturating_add(IDLE_LIFETIME_MS).min(max), max)
}

/// Reads the clock for an expiry decision. Callers pass the clock, not a reading, so the time is
/// taken once the store work has started (inside its transaction): a request that queued behind
/// other store work is judged when it runs, not when it arrived.
pub type Now<'a> = &'a dyn Fn() -> i64;

/// Redeems the invitation hashing to `code_hash` and creates the device with its first bearer,
/// in one transaction. Returns the bearer's expiry, or `None` (changing nothing) for a used,
/// expired or unknown code.
pub fn pair_device(
    conn: &mut Connection,
    code_hash: &[u8],
    device: &NewDevice<'_>,
    now: Now<'_>,
) -> Result<Option<i64>, StoreError> {
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let now_ms = now();
    if !redeem_invitation(&tx, code_hash, now_ms)? {
        return Ok(None);
    }
    let (expires_ms, max_expires_ms) = initial_lifetime(now_ms);
    tx.execute(
        "INSERT INTO devices (device_id, name, bearer_hash, created_ms, expires_ms, max_expires_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            device.device_id,
            device.name,
            device.bearer_hash,
            now_ms,
            expires_ms,
            max_expires_ms
        ],
    )?;
    tx.execute(
        "UPDATE invitations SET device_id = ?2 WHERE code_hash = ?1",
        params![code_hash, device.device_id],
    )?;
    tx.commit()?;
    Ok(Some(expires_ms))
}

/// Which of a device's bearers was presented.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BearerKind {
    /// The current bearer; `expires_ms` is its expiry before this use moved it.
    Current { expires_ms: i64 },
    /// The bearer replaced by the latest rotation, inside its grace window.
    Grace,
}

/// A device that presented a valid bearer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Authenticated {
    pub device_id: String,
    pub kind: BearerKind,
}

struct DeviceRow {
    device_id: String,
    bearer_hash: Vec<u8>,
    expires_ms: i64,
    max_expires_ms: i64,
    previous_valid_until_ms: Option<i64>,
    revoked_ms: Option<i64>,
    /// Set while nobody has presented the current bearer since the rotation that issued it: until
    /// when the replaced bearer may ask for it again.
    retry_until_ms: Option<i64>,
}

fn device_by_bearer(conn: &Connection, hash: &[u8]) -> Result<Option<DeviceRow>, StoreError> {
    Ok(conn
        .query_row(
            "SELECT d.device_id, d.bearer_hash, d.expires_ms, d.max_expires_ms,
                    d.previous_valid_until_ms, d.revoked_ms, r.until_ms
             FROM devices d LEFT JOIN rotation_retry r ON r.device_id = d.device_id
             WHERE d.bearer_hash = ?1 OR d.previous_bearer_hash = ?1",
            [hash],
            |row| {
                Ok(DeviceRow {
                    device_id: row.get(0)?,
                    bearer_hash: row.get(1)?,
                    expires_ms: row.get(2)?,
                    max_expires_ms: row.get(3)?,
                    previous_valid_until_ms: row.get(4)?,
                    revoked_ms: row.get(5)?,
                    retry_until_ms: row.get(6)?,
                })
            },
        )
        .optional()?)
}

/// The presented bearer's standing at `now_ms`, or `None` for an unknown, expired or revoked one.
fn classify(row: &DeviceRow, hash: &[u8], now_ms: i64) -> Option<BearerKind> {
    if row.revoked_ms.is_some() || now_ms >= row.max_expires_ms {
        return None;
    }
    if row.bearer_hash == hash {
        return (now_ms < row.expires_ms).then_some(BearerKind::Current {
            expires_ms: row.expires_ms,
        });
    }
    row.previous_valid_until_ms
        .is_some_and(|until| now_ms < until)
        .then_some(BearerKind::Grace)
}

/// Whether the bearer hashing to `hash`, which [`classify`] refuses, is a replaced one that may
/// still ask for its successor: nobody has presented that successor, so its reply may be lost.
fn may_retry_rotation(row: &DeviceRow, hash: &[u8], now_ms: i64) -> bool {
    row.revoked_ms.is_none()
        && now_ms < row.max_expires_ms
        && row.bearer_hash != hash
        && row.retry_until_ms.is_some_and(|until| now_ms < until)
}

fn slid_expiry(row: &DeviceRow, now_ms: i64) -> i64 {
    now_ms
        .saturating_add(IDLE_LIFETIME_MS)
        .min(row.max_expires_ms)
}

/// Checks the bearer hashing to `hash` at the time `now` gives once this runs. A valid current
/// bearer's expiry slides forward (never past the pairing's maximum), in steps of at least
/// [`SLIDE_STEP_MS`]; a slide that cannot be written never refuses the request. `None` means
/// unknown, expired or revoked.
pub fn authenticate(
    conn: &Connection,
    hash: &[u8],
    now: Now<'_>,
) -> Result<Option<Authenticated>, StoreError> {
    Ok(match admit(conn, hash, now)? {
        Admission::Valid(device) => Some(device),
        Admission::RotateOnly(_) | Admission::Refused => None,
    })
}

/// What a presented bearer may do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Admission {
    /// Every route.
    Valid(Authenticated),
    /// `POST /v1/device/rotate` and nothing else: the bearer was replaced, its grace window is over
    /// and nobody has presented the successor. Any other route is to answer an error the phone
    /// retries, because a 401 would make it give the pairing up.
    RotateOnly(Authenticated),
    /// Unknown, expired or revoked.
    Refused,
}

/// [`authenticate`] that also tells a bearer apart that may only be rotated.
pub fn admit(conn: &Connection, hash: &[u8], now: Now<'_>) -> Result<Admission, StoreError> {
    let now_ms = now();
    let Some(row) = device_by_bearer(conn, hash)? else {
        return Ok(Admission::Refused);
    };
    let Some(kind) = classify(&row, hash, now_ms) else {
        return Ok(if may_retry_rotation(&row, hash, now_ms) {
            Admission::RotateOnly(Authenticated {
                device_id: row.device_id,
                kind: BearerKind::Grace,
            })
        } else {
            Admission::Refused
        });
    };
    if matches!(kind, BearerKind::Current { .. }) {
        if row.retry_until_ms.is_some() {
            successor_presented(conn, hash);
        }
        let slid = slid_expiry(&row, now_ms);
        if slid >= row.expires_ms.saturating_add(SLIDE_STEP_MS)
            || (slid == row.max_expires_ms && slid > row.expires_ms)
        {
            slide(conn, &row.device_id, slid);
        }
    }
    Ok(Admission::Valid(Authenticated {
        device_id: row.device_id,
        kind,
    }))
}

/// Ends the replaced bearer's right to ask again: the current bearer hashing to `hash` arrived.
/// Best effort like [`slide`]; the next use tries again.
fn successor_presented(conn: &Connection, hash: &[u8]) {
    let _ = conn.busy_timeout(Duration::ZERO).and_then(|()| {
        conn.execute(
            "DELETE FROM rotation_retry
             WHERE device_id = (SELECT device_id FROM devices WHERE bearer_hash = ?1)",
            [hash],
        )
    });
    let _ = conn.busy_timeout(super::BUSY_TIMEOUT);
}

/// Moves the stored expiry to `slid`, best effort: the bearer is valid without it, and the next
/// use tries again. It does not wait for another writer, because the caller holds the store. A run
/// of failures (a full disk, the one-off rewrite) is logged once.
fn slide(conn: &Connection, device_id: &str, slid: i64) {
    static FAILING: AtomicBool = AtomicBool::new(false);
    let written = conn.busy_timeout(Duration::ZERO).and_then(|()| {
        conn.execute(
            "UPDATE devices SET expires_ms = ?2
             WHERE device_id = ?1 AND expires_ms < ?2 AND revoked_ms IS NULL",
            params![device_id, slid],
        )
    });
    let _ = conn.busy_timeout(super::BUSY_TIMEOUT);
    match written {
        Ok(_) => FAILING.store(false, Ordering::Relaxed),
        Err(e) if !FAILING.swap(true, Ordering::Relaxed) => {
            let _ = writeln!(
                std::io::stderr(),
                "trackex-hub: could not extend a bearer's expiry ({e}); trying again at its next use"
            );
        }
        Err(_) => {}
    }
}

/// Whether `hash` is the bearer of a current or grace device at `now`, without sliding its
/// expiry or writing anything. Recovery admission uses it before any proof work.
pub fn recognises(conn: &Connection, hash: &[u8], now: Now<'_>) -> Result<bool, StoreError> {
    Ok(device_by_bearer(conn, hash)?.is_some_and(|row| classify(&row, hash, now()).is_some()))
}

/// [`recognises`], or a replaced bearer that may still ask for its successor ([`Admission`]).
/// Read-only as well; the route decides what such a bearer may do.
pub fn recognises_for_rotation(
    conn: &Connection,
    hash: &[u8],
    now: Now<'_>,
) -> Result<bool, StoreError> {
    let now_ms = now();
    Ok(device_by_bearer(conn, hash)?.is_some_and(|row| {
        classify(&row, hash, now_ms).is_some() || may_retry_rotation(&row, hash, now_ms)
    }))
}

/// The outcome of a rotation request.
#[derive(Clone, PartialEq, Eq)]
pub enum Rotation {
    /// A successor bearer, newly issued or re-derived for a retry with the replaced bearer.
    Successor { token: String, expires_ms: i64 },
    /// The expiry cannot move later: nothing was issued and the presented bearer stays current.
    MaxLifetime { expires_ms: i64 },
}

impl fmt::Debug for Rotation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Successor { expires_ms, .. } => f
                .debug_struct("Successor")
                .field("token", &"[redacted]")
                .field("expires_ms", expires_ms)
                .finish(),
            Self::MaxLifetime { expires_ms } => f
                .debug_struct("MaxLifetime")
                .field("expires_ms", expires_ms)
                .finish(),
        }
    }
}

/// Rotates the presented bearer in one transaction.
///
/// With the current bearer it derives the successor from the hub secret and the presented bearer,
/// valid until `min(now + 30 days, pairing maximum)` or the present expiry when that is later (a
/// clock that ran behind must not shorten it), and keeps the
/// replaced bearer valid for [`GRACE_MS`]. When the expiry already reached the pairing maximum
/// before this request (`expires_before_ms`, the expiry before this request's use slid it), no
/// rotation can move it later: it issues nothing and answers [`Rotation::MaxLifetime`]. With the replaced bearer inside its grace window, or
/// later while nobody has presented the successor ([`Admission::RotateOnly`]), it re-derives and
/// returns the same successor. `None` for an unknown, expired or revoked bearer.
/// `fresh_secret` is stored as the hub secret if there is none yet.
pub fn rotate_bearer(
    conn: &mut Connection,
    bearer: &str,
    expires_before_ms: Option<i64>,
    now: Now<'_>,
    fresh_secret: &[u8; 32],
) -> Result<Option<Rotation>, StoreError> {
    let hash = token::sha256(bearer.as_bytes());
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let now_ms = now();
    let Some(row) = device_by_bearer(&tx, &hash)? else {
        return Ok(None);
    };
    let kind = match classify(&row, &hash, now_ms) {
        Some(kind) => kind,
        None if may_retry_rotation(&row, &hash, now_ms) => BearerKind::Grace,
        None => return Ok(None),
    };
    let secret = hub_secret(&tx, fresh_secret)?;
    let mut successor = token::rotation_successor(&secret, &row.device_id, bearer);
    let successor_hash = token::sha256(successor.as_bytes());
    let rotation = match kind {
        BearerKind::Grace => {
            if row.bearer_hash != successor_hash {
                // Only return an older derivation if the earlier hub already issued it.
                successor = token::legacy_rotation_successor(&secret, &row.device_id, &hash);
                if row.bearer_hash != token::sha256(successor.as_bytes()) {
                    return Ok(None);
                }
            }
            Rotation::Successor {
                token: successor,
                expires_ms: row.expires_ms,
            }
        }
        BearerKind::Current { .. } => {
            let new_expiry = slid_expiry(&row, now_ms).max(row.expires_ms);
            let before = expires_before_ms.unwrap_or(row.expires_ms);
            if before >= row.max_expires_ms {
                Rotation::MaxLifetime {
                    expires_ms: row.expires_ms,
                }
            } else {
                tx.execute(
                    "UPDATE devices SET bearer_hash = ?3, previous_bearer_hash = ?2,
                            previous_valid_until_ms = ?4, expires_ms = ?5
                     WHERE device_id = ?1 AND bearer_hash = ?2",
                    params![
                        row.device_id,
                        hash.as_slice(),
                        successor_hash.as_slice(),
                        now_ms.saturating_add(GRACE_MS).min(row.max_expires_ms),
                        new_expiry
                    ],
                )?;
                tx.execute(
                    "INSERT INTO rotation_retry (device_id, until_ms) VALUES (?1, ?2)
                     ON CONFLICT (device_id) DO UPDATE SET until_ms = excluded.until_ms",
                    params![row.device_id, row.expires_ms],
                )?;
                Rotation::Successor {
                    token: successor,
                    expires_ms: new_expiry,
                }
            }
        }
    };
    tx.commit()?;
    Ok(Some(rotation))
}

/// The hub secret, storing `fresh` first when there is none.
pub fn hub_secret(conn: &Connection, fresh: &[u8; 32]) -> Result<Vec<u8>, StoreError> {
    conn.execute(
        "INSERT OR IGNORE INTO hub_secret (id, secret) VALUES (1, ?1)",
        [fresh.as_slice()],
    )?;
    Ok(
        conn.query_row("SELECT secret FROM hub_secret WHERE id = 1", [], |row| {
            row.get(0)
        })?,
    )
}

/// Revokes `device_id` at `now_ms`. Returns false when it is unknown or already revoked.
pub fn revoke_device(conn: &Connection, device_id: &str, now_ms: i64) -> Result<bool, StoreError> {
    let changed = conn.execute(
        "UPDATE devices SET revoked_ms = ?2 WHERE device_id = ?1 AND revoked_ms IS NULL",
        params![device_id, now_ms],
    )?;
    Ok(changed == 1)
}

/// Revokes `device_id` only while `hash` is still a valid bearer of it at `now_ms`: the current
/// bearer, or the replaced one inside its grace window. The check and the revocation are one
/// statement, so a rotation or revocation that landed after the request was authenticated is
/// seen. Returns false when the bearer no longer holds.
pub fn revoke_bearer(
    conn: &Connection,
    device_id: &str,
    hash: &[u8],
    now_ms: i64,
) -> Result<bool, StoreError> {
    let changed = conn.execute(
        "UPDATE devices SET revoked_ms = ?2
         WHERE device_id = ?1 AND revoked_ms IS NULL AND ?2 < max_expires_ms
           AND ((bearer_hash = ?3 AND ?2 < expires_ms)
                OR (previous_bearer_hash = ?3 AND ?2 < previous_valid_until_ms))",
        params![device_id, now_ms, hash],
    )?;
    Ok(changed == 1)
}
