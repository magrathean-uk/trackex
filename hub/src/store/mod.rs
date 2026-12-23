//! SQLite storage: one WAL-mode database with numbered migrations.
//!
//! The module only uses `super`/`self` paths and external crates, so integration tests can also
//! compile it on its own.

pub mod auth;
pub mod geometry;
pub mod invitations;
pub mod migrations;
pub mod points;
pub mod tiles;

use std::collections::BTreeSet;
use std::fmt;
use std::io::Write;
use std::path::Path;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use rusqlite::Connection;

/// How long a store connection waits for another writer.
const BUSY_TIMEOUT: Duration = Duration::from_secs(5);

/// Errors from opening or using the store.
#[derive(Debug)]
pub enum StoreError {
    /// SQLite reported an error.
    Sqlite(rusqlite::Error),
    /// The database was written by a newer hub.
    NewerSchema { found: u32, supported: u32 },
    /// SQLite refused WAL mode (it reported this journal mode instead).
    NotWal(String),
    /// The database file or one of its sidecars could not be made private.
    Io(std::io::Error),
}

impl fmt::Display for StoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sqlite(e) => write!(f, "sqlite: {e}"),
            Self::NewerSchema { found, supported } => write!(
                f,
                "database schema version {found} is newer than this hub supports ({supported})"
            ),
            Self::NotWal(mode) => write!(f, "database refused WAL mode (journal mode {mode})"),
            Self::Io(e) => write!(f, "cannot make the database private: {e}"),
        }
    }
}

impl std::error::Error for StoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Sqlite(e) => Some(e),
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<rusqlite::Error> for StoreError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sqlite(e)
    }
}

/// The hub database.
pub struct Store {
    conn: Connection,
}

impl Store {
    /// Opens (creating if needed) the database at `path`, switches it to WAL mode, enables
    /// foreign keys and applies pending migrations. A new database file is created private
    /// (0600) whatever the umask, and the `-wal` and `-shm` files are kept private too.
    pub fn open(path: &Path) -> Result<Self, StoreError> {
        create_private(path).map_err(StoreError::Io)?;
        let mut conn = Connection::open(path)?;
        // Set first, so two processes opening a new database at once wait instead of failing
        // with SQLITE_BUSY while one of them switches it to WAL.
        conn.busy_timeout(BUSY_TIMEOUT)?;
        // A new file starts in the mode that marks the one-off rewrite of [`scrub_once`] as done;
        // the mode only takes before anything (the switch to WAL included) is written. An
        // existing file is rewritten off the serving path ([`scrub_logged`]), never here.
        let tables: i64 = conn.query_row("SELECT count(*) FROM sqlite_schema", [], |r| r.get(0))?;
        if tables == 0 {
            conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
        }
        let mode: String =
            conn.pragma_update_and_check(None, "journal_mode", "WAL", |row| row.get(0))?;
        if !mode.eq_ignore_ascii_case("wal") {
            return Err(StoreError::NotWal(mode));
        }
        restrict_sidecars(path).map_err(StoreError::Io)?;
        conn.pragma_update(None, "foreign_keys", true)?;
        // FULL, not NORMAL: in WAL mode NORMAL can lose acknowledged commits on a power loss or
        // crash of the host, and the phone never resends a batch the hub has acknowledged. The
        // write volume is a few batches a minute, so the extra sync per commit costs nothing.
        conn.pragma_update(None, "synchronous", "FULL")?;
        flush_drive_cache(&conn)?;
        scrub_deletes(&conn)?;
        migrations::migrate(&mut conn)?;
        clear_old_boxes(&conn);
        Ok(Self { conn })
    }

    /// The underlying connection, for queries the store does not wrap.
    pub fn conn(&self) -> &Connection {
        &self.conn
    }

    /// Mutable access, for transactions.
    pub fn conn_mut(&mut self) -> &mut Connection {
        &mut self.conn
    }
}

/// Clears what deletions by an older hub, or one that stopped half way, left in the box index
/// ([`tiles::clear_spare_cells`]). A hub that cannot write just now serves all the same: every
/// later deletion and start clears it again.
fn clear_old_boxes(conn: &Connection) {
    match tiles::clear_spare_cells(conn) {
        Ok(0) => {}
        // The old bytes stay in the file until the log is written back over them.
        Ok(_) => owe_truncate(conn, true),
        Err(e) => {
            let _ = writeln!(
                std::io::stderr(),
                "trackex-hub: could not clear deleted boxes from the map index: {e}"
            );
        }
    }
}

/// Makes every sync on `conn`, checkpoints included, reach the disk itself on macOS, where a plain
/// `fsync` stops at the drive's own cache and a power cut can still lose it. No effect elsewhere.
pub fn flush_drive_cache(conn: &Connection) -> rusqlite::Result<()> {
    conn.pragma_update(None, "fullfsync", true)?;
    conn.pragma_update(None, "checkpoint_fullfsync", true)?;
    Ok(())
}

/// Makes every later delete on `conn` overwrite the freed bytes (in the database and its WAL)
/// and truncates the WAL to nothing once it has been checkpointed, so a deleted point's
/// coordinates cannot be carved out of the live file. Per connection: every connection that
/// deletes history sets it.
pub fn scrub_deletes(conn: &Connection) -> rusqlite::Result<()> {
    conn.pragma_update(None, "secure_delete", true)?;
    conn.pragma_update(None, "journal_size_limit", 0)?;
    Ok(())
}

/// Checkpoints the WAL into the database and truncates it to nothing, so the frames of rows a
/// delete has just removed do not linger in it. Called after a delete commits; a reader still on
/// an older snapshot can hold the checkpoint back, so it waits on the busy timeout and tries
/// again before it logs that the frames stay. The truncate is then owed: [`retry_owed_truncate`]
/// tries it again on the next use of the store and on a timer, once the reader has let go. A
/// failed log write is ignored, so it never turns a committed delete into an error.
pub fn truncate_wal(conn: &Connection) {
    truncate_wal_logging(conn, &mut std::io::stderr());
}

/// [`truncate_wal`] with its warning written to `log`.
pub fn truncate_wal_logging(conn: &Connection, log: &mut dyn Write) {
    let mut outcome = String::new();
    for _ in 0..3 {
        match checkpoint_truncate(conn) {
            Ok(true) => {
                owe_truncate(conn, false);
                return;
            }
            Ok(false) => outcome = "a reader held it".to_owned(),
            Err(e) => outcome = e.to_string(),
        }
    }
    owe_truncate(conn, true);
    let _ = writeln!(
        log,
        "trackex-hub: could not clear deleted history from the write-ahead log ({outcome}); \
         retrying once the reader lets go"
    );
}

/// Databases (by file path) whose WAL may still hold frames of deleted rows.
static WAL_OWED: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

fn owe_truncate(conn: &Connection, owed: bool) {
    let Some(path) = conn.path().filter(|p| !p.is_empty()) else {
        return;
    };
    let mut set = WAL_OWED.lock().unwrap_or_else(PoisonError::into_inner);
    if owed {
        set.insert(path.to_owned());
    } else {
        set.remove(path);
    }
}

/// A stop after a delete commits can lose the in-memory retry, even before the first
/// checkpoint. At service start conservatively schedule any surviving WAL for the normal
/// nonblocking retry. The managed worker still needs admission to run the checkpoint.
pub(crate) fn resume_wal_cleanup(conn: &Connection) {
    let Some(path) = conn.path().filter(|p| !p.is_empty()) else {
        return;
    };
    match std::fs::metadata(format!("{path}-wal")) {
        Ok(meta) if meta.len() == 0 => (),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        _ => owe_truncate(conn, true),
    }
}

/// True when a truncate of `conn`'s WAL is owed.
pub fn truncate_owed(conn: &Connection) -> bool {
    conn.path().is_some_and(|path| {
        WAL_OWED
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .contains(path)
    })
}

/// True when any database of this process is owed a truncate (the timer's cheap look).
pub fn any_truncate_owed() -> bool {
    !WAL_OWED
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .is_empty()
}

/// Tries an owed truncate once, without waiting on a reader (the caller holds the store), and
/// logs when it clears the log. Returns whether nothing is owed any more.
pub fn retry_owed_truncate(conn: &Connection) -> bool {
    if !truncate_owed(conn) {
        return true;
    }
    let cleared =
        conn.busy_timeout(Duration::ZERO).is_ok() && checkpoint_truncate(conn).unwrap_or(false);
    let _ = conn.busy_timeout(BUSY_TIMEOUT);
    if cleared {
        owe_truncate(conn, false);
        let _ = writeln!(
            std::io::stderr(),
            "trackex-hub: truncated the write-ahead log"
        );
    }
    cleared
}

/// One `wal_checkpoint(TRUNCATE)`: true when it completed.
fn checkpoint_truncate(conn: &Connection) -> rusqlite::Result<bool> {
    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
        row.get::<_, i64>(0)
    })
    .map(|busy| busy == 0)
}

/// True while the one-off rewrite of [`scrub_once`] has not run on this database.
pub fn scrub_pending(conn: &Connection) -> rusqlite::Result<bool> {
    Ok(conn.pragma_query_value(None, "auto_vacuum", |row| row.get::<_, i64>(0))? == 0)
}

/// Rewrites a database that an older hub wrote without secure delete, once, so coordinates it
/// deleted are gone from the free pages too, then truncates the WAL the rewrite went through.
/// The persisted `auto_vacuum` mode records that the rewrite has run: switching it from NONE
/// takes a full VACUUM, and every database this function has rewritten (or created) is
/// INCREMENTAL. Nothing ever runs an incremental vacuum; freed pages are already zeroed by
/// [`scrub_deletes`]. Returns whether it rewrote the file. A failed VACUUM (a full disk, another
/// process holding the database) rolls back and leaves the mode at NONE, so the next start
/// retries it; serving hubs run it in the background ([`scrub_logged`]).
pub fn scrub_once(conn: &Connection) -> rusqlite::Result<bool> {
    if !scrub_pending(conn)? {
        return Ok(false);
    }
    conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
    conn.execute_batch("VACUUM")?;
    truncate_wal(conn);
    Ok(true)
}

/// [`scrub_once`] with its outcome logged.
pub fn scrub_logged(conn: &Connection) {
    let line = match scrub_once(conn) {
        Ok(false) => return,
        Ok(true) => "trackex-hub: rewrote the database to clear deleted history".to_owned(),
        Err(e) => format!(
            "trackex-hub: could not rewrite the database to clear deleted history ({e}); \
             retrying at the next start"
        ),
    };
    let _ = writeln!(std::io::stderr(), "{line}");
}

/// Opens a connection of its own for the one-off rewrite, so [`scrub_logged`] runs beside the
/// serving store instead of under its lock: reads go on from the WAL meanwhile, and a write waits
/// on the busy timeout as it would for any other writer.
pub fn open_for_scrub(path: &Path) -> Result<Connection, StoreError> {
    let conn = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    conn.busy_timeout(BUSY_TIMEOUT)?;
    flush_drive_cache(&conn)?;
    scrub_deletes(&conn)?;
    Ok(conn)
}

/// Creates the database file empty and private (0600, whatever the umask) when it is missing;
/// SQLite reads an empty file as a new database and gives its `-wal` and `-shm` files the
/// database file's mode. A symbolic link to a file that does not exist is refused: SQLite would
/// follow it and create the target with the umask's mode.
fn create_private(path: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let created = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path);
        match created {
            Ok(file) => file.set_permissions(std::fs::Permissions::from_mode(0o600))?,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                if let Err(e) = std::fs::metadata(path) {
                    return Err(if e.kind() == std::io::ErrorKind::NotFound {
                        std::io::Error::new(
                            e.kind(),
                            "the database path is a symbolic link to a file that does not exist; \
                             set `database` to the file itself",
                        )
                    } else {
                        e
                    });
                }
            }
            Err(e) => return Err(e),
        }
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

/// Takes group and other access away from the database's `-wal` and `-shm` files (left behind
/// by a crash or created before the database was made private).
fn restrict_sidecars(path: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for suffix in ["-wal", "-shm"] {
            let mut sidecar = path.as_os_str().to_owned();
            sidecar.push(suffix);
            let sidecar = std::path::PathBuf::from(sidecar);
            match std::fs::metadata(&sidecar) {
                Ok(meta) if meta.permissions().mode() & 0o077 != 0 => {
                    std::fs::set_permissions(&sidecar, std::fs::Permissions::from_mode(0o600))?;
                }
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
        }
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

#[cfg(test)]
mod wal_tests {
    use super::*;

    struct Db(std::path::PathBuf);

    impl Db {
        fn new(tag: &str) -> Self {
            let dir =
                std::env::temp_dir().join(format!("trackex-wal-{tag}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }

        fn carvable(&self, needle: &[u8]) -> bool {
            let wal = std::fs::read(self.0.join("hub.sqlite-wal")).unwrap_or_default();
            wal.windows(needle.len()).any(|w| w == needle)
        }
    }

    impl Drop for Db {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    struct Broken;

    impl Write for Broken {
        fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
            Err(std::io::Error::other("stderr closed"))
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Err(std::io::Error::other("stderr closed"))
        }
    }

    /// Issue #271: a reader that pins the WAL while a delete commits makes the truncate fail; it
    /// is owed, and the first retry after the reader lets go clears the deleted row's frames. The
    /// warning goes to a broken log without failing anything.
    #[test]
    fn store_wal_truncate_is_retried_after_a_pinned_reader_lets_go() {
        let db = Db::new("owed");
        let path = db.0.join("hub.sqlite");
        let store = Store::open(&path).unwrap();
        store
            .conn()
            .busy_timeout(Duration::from_millis(20))
            .unwrap();
        let lat = 50.123_456_789_f64;
        store
            .conn()
            .execute_batch("CREATE TABLE secret (lat REAL)")
            .unwrap();
        store
            .conn()
            .execute("INSERT INTO secret VALUES (?1)", [lat])
            .unwrap();
        let needle = lat.to_be_bytes();
        let reader = Connection::open(&path).unwrap();
        reader
            .execute_batch("BEGIN; SELECT count(*) FROM secret;")
            .unwrap();
        store.conn().execute("DELETE FROM secret", []).unwrap();
        truncate_wal_logging(store.conn(), &mut Broken);
        assert!(truncate_owed(store.conn()));
        assert!(any_truncate_owed());
        assert!(
            db.carvable(&needle),
            "fixture must leave the row in the WAL"
        );
        assert!(
            !retry_owed_truncate(store.conn()),
            "the reader still pins it"
        );
        reader.execute_batch("COMMIT").unwrap();
        assert!(retry_owed_truncate(store.conn()));
        assert!(!truncate_owed(store.conn()));
        assert!(!db.carvable(&needle), "the deleted row is still in the WAL");
    }

    #[tokio::test]
    async fn store_wal_truncate_recovers_after_writer_exit_with_pinned_reader() {
        const CHILD: &str = "TRACKEX_TEST_WAL_WRITER";
        if let Some(path) = std::env::var_os(CHILD) {
            let writer = Store::open(Path::new(&path)).unwrap();
            assert_eq!(
                writer
                    .conn()
                    .execute("DELETE FROM synthetic_marker", [])
                    .unwrap(),
                1
            );
            // Exit immediately after commit, without destructors or a checkpoint.
            std::process::exit(42);
        }

        let db = Db::new("restart-owed");
        let path = db.0.join("hub.sqlite");
        let store = Store::open(&path).unwrap();
        let marker = b"synthetic-wal-restart-marker";
        store
            .conn()
            .execute_batch("CREATE TABLE synthetic_marker (value BLOB)")
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO synthetic_marker VALUES (?1)",
                [marker.as_slice()],
            )
            .unwrap();
        let reader = Connection::open(&path).unwrap();
        reader
            .execute_batch("BEGIN; SELECT count(*) FROM synthetic_marker;")
            .unwrap();
        drop(store);
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("store_wal_truncate_recovers_after_writer_exit_with_pinned_reader")
            .env(CHILD, &path)
            .status()
            .unwrap();
        assert_eq!(status.code(), Some(42));
        assert!(db.carvable(marker));
        assert!(!truncate_owed(&reader));
        let state = crate::api::ApiState::with_clock(path, std::sync::Arc::new(|| 0));
        state.scrub_in_background();
        // The scrub records the debt once it has looked at the file; the process has no event for that, so
        // poll for it. The bound only turns a lost event into a clear failure: a loaded machine is slow to
        // start the background work, and that is not what this test is about.
        let deadline = std::time::Instant::now() + Duration::from_secs(60);
        while !truncate_owed(&reader) && std::time::Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            truncate_owed(&reader),
            "the background scrub never recorded the owed truncate within 60 s"
        );
        state.with_store(|_| Ok(())).await.unwrap();
        assert!(truncate_owed(&reader));
        reader.execute_batch("COMMIT").unwrap();
        state.with_store(|_| Ok(())).await.unwrap();
        assert!(!truncate_owed(&reader));
        assert!(!db.carvable(marker));
        assert_eq!(
            reader
                .query_row("SELECT count(*) FROM synthetic_marker", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
}
