//! Consistent database snapshots for the nightly backup (`trackex-hub backup --out <dir>`).
//!
//! A snapshot is written with `VACUUM INTO` into a hidden `.partial` file of its own (named by
//! process and sequence, so two snapshots into one directory never share it) that is created
//! empty and private (0600) first, inside a directory created private (0700). It is published
//! as `trackex-<UTC stamp>.sqlite` and the directory synced, so a reader that globs
//! `trackex-*.sqlite` never sees a half-written file, no other user can read the snapshot while
//! it is being written, and a power cut after the snapshot is reported cannot lose its name. A
//! snapshot holds a lock on the directory while it writes, so the staging files an interrupted one
//! left there are known to be nobody's and are removed first.
//!
//! Retention takes the same lock. A [`Published`] snapshot keeps it from publication until the
//! older copies are gone, so overlapping backups never remove each other's only copy.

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

/// A snapshot just published. It holds the directory's lock until it is dropped, so no other
/// snapshot or retention runs in between.
#[derive(Debug)]
pub struct Published {
    path: PathBuf,
    dir: PathBuf,
    _lock: Option<std::fs::File>,
}

impl Published {
    /// The snapshot's path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// [`prune`] under the lock this snapshot still holds, never counting or removing the file
    /// `live` leads to, the hub's own database.
    pub fn prune(
        &self,
        keep: usize,
        finished: bool,
        live: &Path,
    ) -> Result<Vec<PathBuf>, BackupError> {
        prune_locked(&self.dir, keep, &self.path, finished, Some(live))
    }
}

/// Writes a snapshot of `conn`'s main database into `out_dir` (created if missing) and returns
/// its path. Never overwrites an existing snapshot and leaves no partial file on failure.
pub fn snapshot(conn: &Connection, out_dir: &Path, now_ms: i64) -> Result<PathBuf, BackupError> {
    publish(conn, out_dir, now_ms).map(|published| published.path)
}

/// [`snapshot`], keeping the directory's lock for the retention that follows.
fn publish(conn: &Connection, out_dir: &Path, now_ms: i64) -> Result<Published, BackupError> {
    create_private_dir(out_dir)?;
    let lock = lock_dir(out_dir)?;
    #[cfg(unix)]
    remove_stale_staging(out_dir)?;
    let name = snapshot_name(now_ms);
    let target = out_dir.join(&name);
    if target.exists() {
        return Err(BackupError::Exists(target));
    }
    let path = snapshot_staged(conn, out_dir, &target, &out_dir.join(staging_name(&name)))?;
    Ok(Published {
        path,
        dir: out_dir.to_path_buf(),
        _lock: lock,
    })
}

/// Waits for and takes the lock of the snapshot directory `dir`, held until the file is dropped.
/// It is on the directory, not a staging file: on macOS a lock there would shut out SQLite's own.
fn lock_dir(dir: &Path) -> std::io::Result<Option<std::fs::File>> {
    #[cfg(unix)]
    {
        let directory = std::fs::File::open(dir)?;
        directory.lock()?;
        Ok(Some(directory))
    }
    #[cfg(not(unix))]
    {
        let _ = dir;
        Ok(None)
    }
}

/// Removes the staging files, and their rollback journals, that interrupted snapshots left in
/// `dir`. The caller holds the directory's lock, so no live snapshot owns one.
#[cfg(unix)]
fn remove_stale_staging(dir: &Path) -> std::io::Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        if name
            .to_str()
            .is_some_and(|name| name.starts_with('.') && crate::cli::is_snapshot_file(name))
            && entry.file_type()?.is_file()
        {
            std::fs::remove_file(entry.path())?;
        }
    }
    Ok(())
}

/// [`snapshot`] through the staging file `partial`. The file is removed on failure only once
/// this call has created it: a name that already exists belongs to another invocation (process
/// ids repeat across process namespaces sharing one directory), and its file is not ours to delete.
fn snapshot_staged(
    conn: &Connection,
    out_dir: &Path,
    target: &Path,
    partial: &Path,
) -> Result<PathBuf, BackupError> {
    create_staging(partial)?;
    let written =
        write_partial(conn, partial).and_then(|()| publish_partial(partial, target, out_dir));
    if let Err(e) = written {
        let _ = std::fs::remove_file(partial);
        return Err(e);
    }
    sync_dir(out_dir)?;
    Ok(target.to_path_buf())
}

/// Gives the staged file its name, never over an existing one: [`publish`] holds the directory's
/// lock, so no other snapshot can take the name between the check and the rename.
#[cfg(unix)]
fn publish_partial(partial: &Path, target: &Path, _out_dir: &Path) -> Result<(), BackupError> {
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

/// Keeps `keep` snapshots (files named as [`snapshot_name`] names them) in `dir` and removes the rest,
/// oldest first by name (the UTC stamp); returns the removed paths. `published`, the one just written, always stays: with
/// a wrong clock its stamp can be older than the others'. Copies whose schema version a newer
/// snapshot also has go before any other, and until the upgrade is `finished` nothing else goes, so
/// its retries never remove the only snapshot at the schema it started from. It takes the
/// directory's lock; a caller that has a [`Published`] uses [`Published::prune`].
pub fn prune(
    dir: &Path,
    keep: usize,
    published: &Path,
    finished: bool,
) -> Result<Vec<PathBuf>, BackupError> {
    let _lock = lock_dir(dir)?;
    prune_locked(dir, keep, published, finished, None)
}

/// [`prune`] that never counts or removes the file `live` leads to, the hub's own database.
pub fn prune_sparing(
    dir: &Path,
    keep: usize,
    published: &Path,
    finished: bool,
    live: &Path,
) -> Result<Vec<PathBuf>, BackupError> {
    let _lock = lock_dir(dir)?;
    prune_locked(dir, keep, published, finished, Some(live))
}

/// The retention of [`prune`]. The caller holds the directory's lock.
fn prune_locked(
    dir: &Path,
    keep: usize,
    published: &Path,
    finished: bool,
    live: Option<&Path>,
) -> Result<Vec<PathBuf>, BackupError> {
    let live = match live {
        Some(live) => file_identity(live)?,
        None => None,
    };
    let mut snapshots = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        // The exact name, because `dir` can be a folder of the owner's own: a copy they named
        // themselves is not one of these.
        if !name.starts_with('.')
            && crate::cli::is_snapshot_file(name)
            && entry.file_type()?.is_file()
            && (live.is_none() || file_identity(&entry.path())? != live)
        {
            snapshots.push((entry.path(), schema_version(&entry.path())));
        }
    }
    snapshots.sort();
    let mut removed = Vec::new();
    for repeats_only in [true, false] {
        if !repeats_only && !finished {
            break;
        }
        let mut at = 0;
        while snapshots.len() > keep && at < snapshots.len() {
            let (path, version) = &snapshots[at];
            let repeated =
                version.is_some() && snapshots[at + 1..].iter().any(|(_, v)| v == version);
            if path == published || (repeats_only && !repeated) {
                at += 1;
            } else {
                removed.push(snapshots.remove(at).0);
            }
        }
    }
    for path in &removed {
        std::fs::remove_file(path)?;
    }
    if !removed.is_empty() {
        sync_dir(dir)?;
    }
    Ok(removed)
}

/// What tells the file `path` leads to apart from any other, whatever it is called; `None` when
/// there is none.
#[cfg(unix)]
fn file_identity(path: &Path) -> std::io::Result<Option<(u64, u64)>> {
    use std::os::unix::fs::MetadataExt;
    match std::fs::metadata(path) {
        Ok(meta) => Ok(Some((meta.dev(), meta.ino()))),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

#[cfg(not(unix))]
fn file_identity(path: &Path) -> std::io::Result<Option<PathBuf>> {
    match path.canonicalize() {
        Ok(path) => Ok(Some(path)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

/// The schema version (`PRAGMA user_version`) in a snapshot's file header, read without opening it
/// as a database; `None` when it is not a SQLite file.
fn schema_version(snapshot: &Path) -> Option<u32> {
    let mut header = [0; 64];
    let mut file = std::fs::File::open(snapshot).ok()?;
    std::io::Read::read_exact(&mut file, &mut header).ok()?;
    header
        .starts_with(b"SQLite format 3\0")
        .then(|| u32::from_be_bytes([header[60], header[61], header[62], header[63]]))
}

/// Opens the existing database at `database` (never creating one) and snapshots it.
pub fn snapshot_file(database: &Path, out_dir: &Path, now_ms: i64) -> Result<PathBuf, BackupError> {
    publish_file(database, out_dir, now_ms).map(|published| published.path)
}

/// [`snapshot_file`], keeping the directory's lock for the retention that follows.
pub fn publish_file(
    database: &Path,
    out_dir: &Path,
    now_ms: i64,
) -> Result<Published, BackupError> {
    let conn = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(BUSY_TIMEOUT)?;
    publish(&conn, out_dir, now_ms)
}

/// Creates the empty, private staging file; it must not exist. VACUUM INTO accepts an existing
/// empty file, so the partial is created private before any database page is written into it.
fn create_staging(partial: &Path) -> std::io::Result<()> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    drop(options.open(partial)?);
    Ok(())
}

fn write_partial(conn: &Connection, partial: &Path) -> Result<(), BackupError> {
    let path = partial.to_str().ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "snapshot path is not UTF-8",
        )
    })?;
    conn.execute("VACUUM INTO ?1", [path])?;
    std::fs::File::open(partial)?.sync_all()?;
    Ok(())
}

/// Creates `dir` and any missing parents with mode 0700; an existing directory is left as it is.
/// The parent of every directory created is synced, so a first backup that reports success has
/// its directory entry on disk, not only the snapshot inside it.
fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    let mut missing = Vec::new();
    let mut at = dir;
    while !at.exists() {
        missing.push(at);
        match at.parent() {
            Some(parent) if !parent.as_os_str().is_empty() => at = parent,
            _ => break,
        }
    }
    if missing.is_empty() {
        return if dir.is_dir() {
            Ok(())
        } else {
            Err(std::io::Error::new(
                std::io::ErrorKind::AlreadyExists,
                "the snapshot directory is not a directory",
            ))
        };
    }
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    for created in missing.into_iter().rev() {
        match builder.create(created) {
            Ok(()) => {}
            // Another invocation made it first.
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists && created.is_dir() => {}
            Err(e) => return Err(e),
        }
        let parent = created
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        sync_dir(parent)?;
    }
    Ok(())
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

    /// Review residual: a staging name another invocation already holds is refused without
    /// deleting that invocation's file.
    #[test]
    fn a_taken_staging_name_is_left_alone() {
        let dir = std::env::temp_dir().join(staging_name("snapshot-staging-test"));
        std::fs::create_dir(&dir).unwrap();
        let (partial, target) = (dir.join("staging"), dir.join("snapshot"));
        std::fs::write(&partial, b"another invocation").unwrap();
        let conn = Connection::open_in_memory().unwrap();

        let result = snapshot_staged(&conn, &dir, &target, &partial);
        let kept = std::fs::read(&partial).ok();
        let published = target.exists();
        let _ = std::fs::remove_dir_all(&dir);

        assert!(
            matches!(&result, Err(BackupError::Io(e)) if e.kind() == std::io::ErrorKind::AlreadyExists),
            "{result:?}"
        );
        assert_eq!(kept.as_deref(), Some(&b"another invocation"[..]));
        assert!(!published);
    }

    /// A staging file this call created is still removed when the snapshot fails.
    #[test]
    fn own_staging_file_is_removed_on_failure() {
        let dir = std::env::temp_dir().join(staging_name("snapshot-own-staging-test"));
        std::fs::create_dir(&dir).unwrap();
        let (partial, target) = (dir.join("staging"), dir.join("snapshot"));
        std::fs::write(&target, b"published").unwrap();
        let conn = Connection::open_in_memory().unwrap();

        let result = snapshot_staged(&conn, &dir, &target, &partial);
        let left = partial.exists();
        let _ = std::fs::remove_dir_all(&dir);

        assert!(matches!(result, Err(BackupError::Exists(_))), "{result:?}");
        assert!(!left);
    }

    /// Until the upgrade is finished only a repeated schema version goes, and the snapshot just
    /// written stays even when a wrong clock gave it the oldest name.
    #[test]
    fn prune_keeps_each_version_until_finished_and_always_the_published_snapshot() {
        let dir = std::env::temp_dir().join(staging_name("snapshot-prune-test"));
        std::fs::create_dir(&dir).unwrap();
        let write = |stamp: &str, version: u32| {
            let mut header = [0_u8; 64];
            header[..16].copy_from_slice(b"SQLite format 3\0");
            header[60..].copy_from_slice(&version.to_be_bytes());
            let path = dir.join(format!("trackex-{stamp}.sqlite"));
            std::fs::write(&path, header).unwrap();
            path
        };
        let published = write("19700101T000000Z", 11);
        let oldest = write("20260101T000000Z", 9);
        let older = write("20260102T000000Z", 10);
        let repeated = write("20260103T000000Z", 11);
        let newest = write("20260104T000000Z", 11);

        let failed = prune(&dir, 3, &published, false).unwrap();
        let failed_again = prune(&dir, 3, &published, false).unwrap();
        let finished = prune(&dir, 3, &published, true).unwrap();
        let kept = [&published, &older, &newest].map(|path| path.exists());
        std::fs::remove_dir_all(&dir).unwrap();

        assert_eq!(failed, [repeated]);
        assert!(failed_again.is_empty(), "{failed_again:?}");
        assert_eq!(finished, [oldest]);
        assert_eq!(kept, [true; 3]);
    }

    /// Nested missing directories are created private, and a file in the way is refused.
    #[cfg(unix)]
    #[test]
    fn private_dir_creates_missing_parents_at_0700() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(staging_name("snapshot-dir-test"));
        let nested = root.join("a").join("b");
        create_private_dir(&nested).unwrap();
        create_private_dir(&nested).unwrap();
        let modes: Vec<u32> = [&root, &root.join("a"), &nested]
            .iter()
            .map(|d| std::fs::metadata(d).unwrap().permissions().mode() & 0o777)
            .collect();
        let file = root.join("file");
        std::fs::write(&file, b"x").unwrap();
        let in_the_way = create_private_dir(&file);
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(modes, [0o700, 0o700, 0o700]);
        assert!(in_the_way.is_err());
    }
}
