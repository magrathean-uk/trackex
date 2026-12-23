//! Single-use invitations (interface 6).

use rusqlite::{Connection, params};

use super::StoreError;

/// Stores a new invitation by the hash of its one-time code.
pub fn insert_invitation(
    conn: &Connection,
    code_hash: &[u8],
    created_ms: i64,
    expires_ms: i64,
) -> Result<(), StoreError> {
    conn.execute(
        "INSERT INTO invitations (code_hash, created_ms, expires_ms) VALUES (?1, ?2, ?3)",
        params![code_hash, created_ms, expires_ms],
    )?;
    Ok(())
}

/// Marks an unused, unexpired invitation used at `now_ms`. Returns false, changing nothing,
/// for a used, expired or unknown code.
pub fn redeem_invitation(
    conn: &Connection,
    code_hash: &[u8],
    now_ms: i64,
) -> Result<bool, StoreError> {
    let changed = conn.execute(
        "UPDATE invitations SET used_ms = ?2
         WHERE code_hash = ?1 AND used_ms IS NULL AND expires_ms > ?2",
        params![code_hash, now_ms],
    )?;
    Ok(changed == 1)
}

/// Ends every unused invitation that is still open at `now_ms` and returns how many there were. It
/// moves their expiry and leaves `used_ms` alone: a managed hub counts used invitations as redeemed.
pub fn cancel_unused(conn: &Connection, now_ms: i64) -> Result<usize, StoreError> {
    Ok(conn.execute(
        "UPDATE invitations SET expires_ms = ?1 WHERE used_ms IS NULL AND expires_ms > ?1",
        params![now_ms],
    )?)
}

/// Whether `code_hash` names an unused invitation unexpired at `now_ms`, read without writing.
/// Managed recovery admission checks it before any proof work; redemption still decides.
pub fn is_redeemable(conn: &Connection, code_hash: &[u8], now_ms: i64) -> Result<bool, StoreError> {
    Ok(conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM invitations
         WHERE code_hash = ?1 AND used_ms IS NULL AND expires_ms > ?2)",
        params![code_hash, now_ms],
        |row| row.get(0),
    )?)
}
