//! Consistent database snapshots for the nightly backup (`trackex-hub backup --out <dir>`).
//!
//! A snapshot is written with `VACUUM INTO` into a hidden `.partial` file that is created empty
//! and private (0600) first, inside a directory created private (0700), and then renamed to
//! `trackex-<UTC stamp>.sqlite`, so a reader that globs `trackex-*.sqlite` never sees a
//! half-written file and no other user can read the snapshot while it is being written.

use std::fmt;
use std::path::{Path, PathBuf};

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
    let partial = out_dir.join(format!(".{name}.partial"));
    remove_if_present(&partial)?;
    let written = write_partial(conn, &partial).and_then(|()| {
        std::fs::rename(&partial, &target)?;
        Ok(())
    });
    if let Err(e) = written {
        let _ = std::fs::remove_file(&partial);
        return Err(e);
    }
    Ok(target)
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

fn remove_if_present(path: &Path) -> std::io::Result<()> {
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}
