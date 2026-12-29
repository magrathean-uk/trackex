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
    include_str!("../../migrations/0014_watch_gap_geometry.sql"),
    include_str!("../../migrations/0015_purged_runs.sql"),
    include_str!("../../migrations/0016_coarse_level_guards.sql"),
    include_str!("../../migrations/0017_purged_run_history.sql"),
    include_str!("../../migrations/0018_purged_run_split.sql"),
    include_str!("../../migrations/0019_purged_run_by_from.sql"),
    include_str!("../../migrations/0020_store_mark.sql"),
    include_str!("../../migrations/0021_position_jumps.sql"),
    include_str!("../../migrations/0022_rotation_retry.sql"),
    include_str!("../../migrations/0023_purge_cache_repair.sql"),
];

/// The schema version this build writes and reads.
pub const LATEST: u32 = MIGRATIONS.len() as u32;

/// How a migration may change the witnessed logical digest of a managed history.
#[derive(Clone, Copy, Debug)]
pub enum DigestRule {
    /// The logical history (points, deletion keys, Watch gap markers and purged runs) digests
    /// exactly as before the migration.
    Unchanged,
    /// The migration rewrites digested rows. The function computes, from the state before the
    /// migration and inside the same transaction, the exact logical digest expected after it.
    Transform(fn(&Connection) -> rusqlite::Result<String>),
}

/// One migration as a managed hub applies it: its SQL and its declared digest rule.
#[derive(Clone, Copy, Debug)]
pub struct Step {
    pub sql: &'static str,
    pub digest: DigestRule,
}

/// The declared digest rule of migration `version` (1-based). Every released migration keeps the
/// logical history unchanged; a migration that rewrites digested rows must declare its
/// [`DigestRule::Transform`] here, or a managed `migrate` refuses it and rolls back.
pub fn digest_rule(version: u32) -> DigestRule {
    debug_assert!((1..=LATEST).contains(&version));
    match version {
        18 => DigestRule::Transform(digest_after_purged_run_split),
        _ => DigestRule::Unchanged,
    }
}

/// Migration 18 splits purged runs an integrate build wrote too wide (issue #270), a rewrite of
/// digested rows. Its expected digest is that of its own result: the split is a pure function of
/// the stored runs, tombstones and points, so it is computed under a savepoint and rolled back.
fn digest_after_purged_run_split(conn: &Connection) -> rusqlite::Result<String> {
    conn.execute_batch("SAVEPOINT purged_run_split")?;
    let digest = conn
        .execute_batch(MIGRATIONS[17])
        .and_then(|()| crate::recovery::logical_digest(conn));
    conn.execute_batch("ROLLBACK TO purged_run_split; RELEASE purged_run_split")?;
    digest
}

/// Every migration with its digest rule, in order: step `n` (0-based) moves `user_version` from
/// `n` to `n + 1`.
pub fn steps() -> Vec<Step> {
    (1..=LATEST)
        .zip(MIGRATIONS)
        .map(|(version, sql)| Step {
            sql,
            digest: digest_rule(version),
        })
        .collect()
}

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
    migrate_to(conn, LATEST)
}

/// [`migrate`] up to `target` (at most [`LATEST`]) only: an upgrade test stops before the later
/// migrations that drop the caches it checks.
pub fn migrate_to(conn: &mut Connection, target: u32) -> Result<usize, StoreError> {
    let target = target.min(LATEST);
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
        if found >= target {
            tx.commit()?;
            return Ok(applied);
        }
        tx.execute_batch(MIGRATIONS[found as usize])?;
        tx.pragma_update(None, "user_version", found + 1)?;
        tx.commit()?;
        applied += 1;
    }
}
