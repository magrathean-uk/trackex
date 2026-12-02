//! Consistent database snapshots for the nightly backup (`trackex-hub backup --out <dir>`).
//!
//! A snapshot is written with `VACUUM INTO` into a hidden `.partial` file of its own (named by
//! process and sequence, so two snapshots into one directory never share it) that is created
//! empty and private (0600) first, inside a directory created private (0700). It is published
//! as `trackex-<UTC stamp>.sqlite` and the directory synced, so a reader that globs
//! `trackex-*.sqlite` never sees a half-written file, no other user can read the snapshot while
//! it is being written, and a power cut after the snapshot is reported cannot lose its name.

#[cfg(unix)]
pub mod recovery;

use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use rusqlite::{Connection, OpenFlags};

use crate::store::points::day_key;

/// How long a snapshot waits for a writer (ingest) to release its lock.
const BUSY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// Why a snapshot was not written.
#[derive(Debug)]
pub enum BackupError {
    /// SQLite refused to open the database or to write the snapshot.
    Sqlite(rusqlite::Error),
    /// The output directory or the snapshot file could not be prepared.
    Io(std::io::Error),
    /// A snapshot with this name already exists; nothing was overwritten.
    Exists(PathBuf),
}

impl fmt::Display for BackupError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sqlite(e) => write!(f, "snapshot failed: {e}"),
            Self::Io(e) => write!(f, "snapshot failed: {e}"),
            Self::Exists(path) => write!(f, "snapshot {} already exists", path.display()),
        }
    }
}

impl std::error::Error for BackupError {}

impl From<rusqlite::Error> for BackupError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sqlite(e)
    }
}

impl From<std::io::Error> for BackupError {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

/// `YYYYMMDDTHHMMSSZ` for a UTC time in milliseconds.
pub fn utc_stamp(now_ms: i64) -> String {
    let day = day_key(now_ms, 0).replace('-', "");
    let secs = now_ms.div_euclid(1000).rem_euclid(86_400);
    format!(
        "{day}T{:02}{:02}{:02}Z",
        secs / 3600,
        secs / 60 % 60,
        secs % 60
    )
}

/// The file name of the snapshot taken at `now_ms`.
pub fn snapshot_name(now_ms: i64) -> String {
    format!("trackex-{}.sqlite", utc_stamp(now_ms))
}

/// Writes a snapshot of `conn`'s main database into `out_dir` (created if missing) and returns
/// its path. Never overwrites an existing snapshot and leaves no partial file on failure.
pub fn snapshot(conn: &Connection, out_dir: &Path, now_ms: i64) -> Result<PathBuf, BackupError> {
    create_private_dir(out_dir)?;
    let name = snapshot_name(now_ms);
    let target = out_dir.join(&name);
    if target.exists() {
        return Err(BackupError::Exists(target));
    }
    let partial = out_dir.join(staging_name(&name));
    let written =
        write_partial(conn, &partial).and_then(|()| publish_partial(&partial, &target, out_dir));
    if let Err(e) = written {
        let _ = std::fs::remove_file(&partial);
        return Err(e);
    }
    sync_dir(out_dir)?;
    Ok(target)
}

#[cfg(unix)]
fn publish_partial(partial: &Path, target: &Path, out_dir: &Path) -> Result<(), BackupError> {
    let directory = std::fs::File::open(out_dir)?;
    directory.lock()?;
    if target.try_exists()? {
        return Err(BackupError::Exists(target.to_path_buf()));
    }
    std::fs::rename(partial, target)?;
    Ok(())
}

#[cfg(not(unix))]
fn publish_partial(partial: &Path, target: &Path, _out_dir: &Path) -> Result<(), BackupError> {
    match std::fs::hard_link(partial, target) {
        Ok(()) => std::fs::remove_file(partial).map_err(BackupError::Io),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            Err(BackupError::Exists(target.to_path_buf()))
        }
        Err(e) => Err(BackupError::Io(e)),
    }
}

/// A staging file name no other snapshot uses at the same time: the snapshot's name, this
/// process and a per-process sequence number (the partial is created with `create_new`, so a
/// leftover of a crashed process with a reused id fails loudly instead of being shared).
fn staging_name(name: &str) -> String {
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    let sequence = SEQUENCE.fetch_add(1, Ordering::Relaxed);
    format!(".{name}.{}-{sequence}.partial", std::process::id())
}

/// Makes directory entry changes in `dir` durable.
fn sync_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = dir;
    Ok(())
}

/// Keeps the newest `keep` snapshots (`trackex-*.sqlite`, newest by name, which is the UTC
/// stamp) in `dir` and removes the rest; returns the removed paths.
pub fn prune(dir: &Path, keep: usize) -> Result<Vec<PathBuf>, BackupError> {
    let mut snapshots = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if name.starts_with("trackex-") && name.ends_with(".sqlite") && entry.file_type()?.is_file()
        {
            snapshots.push(entry.path());
        }
    }
    snapshots.sort();
    let excess = snapshots.len().saturating_sub(keep);
    let removed: Vec<PathBuf> = snapshots.drain(..excess).collect();
    for path in &removed {
        std::fs::remove_file(path)?;
    }
    if !removed.is_empty() {
        sync_dir(dir)?;
    }
    Ok(removed)
}

/// Opens the existing database at `database` (never creating one) and snapshots it.
pub fn snapshot_file(database: &Path, out_dir: &Path, now_ms: i64) -> Result<PathBuf, BackupError> {
    let conn = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(BUSY_TIMEOUT)?;
    snapshot(&conn, out_dir, now_ms)
}

fn write_partial(conn: &Connection, partial: &Path) -> Result<(), BackupError> {
    let path = partial.to_str().ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "snapshot path is not UTF-8",
        )
    })?;
    // VACUUM INTO accepts an existing empty file, so the partial is created private before
    // any database page is written into it.
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    drop(options.open(partial)?);
    conn.execute("VACUUM INTO ?1", [path])?;
    std::fs::File::open(partial)?.sync_all()?;
    Ok(())
}

/// Creates `dir` and any missing parents with mode 0700; an existing directory is left as it is.
fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(dir)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn staged_snapshot_cannot_replace_a_published_snapshot() {
        let dir = std::env::temp_dir().join(staging_name("snapshot-publish-test"));
        std::fs::create_dir(&dir).unwrap();
        let (partial, target) = (dir.join("partial"), dir.join("snapshot"));
        std::fs::write(&partial, b"staged").unwrap();
        std::fs::write(&target, b"published").unwrap();

        let result = publish_partial(&partial, &target, &dir);
        let published = std::fs::read(&target).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();

        assert_eq!(published, b"published", "published snapshot was replaced");
        assert!(matches!(result, Err(BackupError::Exists(path)) if path == target));
    }
}
