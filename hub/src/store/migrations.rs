//! Numbered schema migrations tracked in `PRAGMA user_version`.

use rusqlite::{Connection, TransactionBehavior};

use super::StoreError;

/// Every migration in order; migration `n` (1-based) sets `user_version` to `n`.
pub const MIGRATIONS: &[&str] = &[
    include_str!("../../migrations/0001_initial.sql"),
    include_str!("../../migrations/0002_hub_secret.sql"),
    include_str!("../../migrations/0003_day_index.sql"),
    include_str!("../../migrations/0004_import_identity.sql"),
    include_str!("../../migrations/0005_import_run.sql"),
    include_str!("../../migrations/0006_tiles.sql"),
    include_str!("../../migrations/0007_line_boxes.sql"),
    include_str!("../../migrations/0008_tile_summary.sql"),
    include_str!("../../migrations/0009_visit_stop_markers.sql"),
    include_str!("../../migrations/0010_tile_cache_budget.sql"),
    include_str!("../../migrations/0011_recovery_state.sql"),
    include_str!("../../migrations/0012_watch_privacy_gaps.sql"),
    include_str!("../../migrations/0013_history_changes.sql"),
];

/// The schema version this build writes and reads.
pub const LATEST: u32 = MIGRATIONS.len() as u32;

/// Reads `PRAGMA user_version`.
pub fn version(conn: &Connection) -> Result<u32, StoreError> {
    Ok(conn.pragma_query_value(None, "user_version", |row| row.get(0))?)
}

/// Applies every pending migration, each in its own transaction with its version bump.
/// Returns how many were applied; a database at `LATEST` is left untouched (0).
///
/// Each step takes the write lock first (`BEGIN IMMEDIATE`) and reads `user_version` inside the
/// transaction, so two processes starting together apply each migration exactly once: the second
/// waits for the lock (the connection's busy timeout) and then sees the version already bumped.
pub fn migrate(conn: &mut Connection) -> Result<usize, StoreError> {
    let mut applied = 0;
    loop {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let found = version(&tx)?;
        if found > LATEST {
            return Err(StoreError::NewerSchema {
                found,
                supported: LATEST,
            });
        }
        if found == LATEST {
            tx.commit()?;
            return Ok(applied);
        }
        tx.execute_batch(MIGRATIONS[found as usize])?;
        tx.pragma_update(None, "user_version", found + 1)?;
        tx.commit()?;
        applied += 1;
    }
}
