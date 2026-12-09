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

use std::fmt;
use std::path::Path;
use std::time::Duration;

use rusqlite::Connection;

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
        conn.busy_timeout(Duration::from_secs(5))?;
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
        scrub_deletes(&conn)?;
        migrations::migrate(&mut conn)?;
        scrub_once(&conn);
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

/// Makes every later delete on `conn` overwrite the freed bytes (in the database and its WAL)
/// and truncates the WAL to nothing once it has been checkpointed, so a deleted point's
/// coordinates cannot be carved out of the live file. Per connection: every connection that
/// deletes history sets it.
pub fn scrub_deletes(conn: &Connection) -> rusqlite::Result<()> {
    conn.pragma_update(None, "secure_delete", true)?;
    conn.pragma_update(None, "journal_size_limit", 0)?;
    Ok(())
}

/// Rewrites a database that an older hub wrote without secure delete, once, so coordinates it
/// deleted are gone from the free pages too. The persisted `auto_vacuum` mode records that the
/// rewrite has run: switching it from NONE takes a full VACUUM, and every database this function
/// has rewritten (or created) is INCREMENTAL. Nothing ever runs an incremental vacuum; freed pages
/// are already zeroed by [`scrub_deletes`]. Best effort: a failed VACUUM (a full disk, another
/// process holding the database) rolls back, leaves the mode at NONE and is retried at the next
/// open, and the hub serves meanwhile.
pub(crate) fn scrub_once(conn: &Connection) {
    let result = (|| -> rusqlite::Result<()> {
        let mode: i64 = conn.pragma_query_value(None, "auto_vacuum", |row| row.get(0))?;
        if mode != 0 {
            return Ok(());
        }
        conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
        conn.execute_batch("VACUUM")
    })();
    if let Err(e) = result {
        eprintln!(
            "trackex-hub: could not rewrite the database to clear deleted history ({e}); \
             retrying at the next start"
        );
    }
}

/// Creates the database file empty and private (0600, whatever the umask) when it is missing;
/// SQLite reads an empty file as a new database and gives its `-wal` and `-shm` files the
/// database file's mode.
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
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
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
