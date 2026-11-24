//! Command line: `trackex-hub [--config <path>] <command>`.
//!
//! Commands: `serve`, `invite`, `devices`, `revoke <device-id>`, `migrate` and
//! `backup --out <dir>`. `serve` runs HTTPS with the hub's self-signed certificate (created on
//! first start) and also answers `GET /readyz` with database readiness.

use std::ffi::OsString;
use std::fmt;
use std::fs::{File, OpenOptions, TryLockError};
use std::io::ErrorKind;
use std::net::{SocketAddr, TcpListener};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use serde::Serialize;

use crate::api::{self, ApiState};
use crate::auth::{self, token};
use crate::config::Config;
use crate::store::{Store, invitations, migrations};
use crate::{backup, server, tls};

/// The configuration file read when `--config` is not given.
pub const DEFAULT_CONFIG: &str = "/etc/trackex-hub/config.toml";

/// Usage text printed by `--help` and after a usage error.
pub const USAGE: &str = "usage: trackex-hub [--config <path>] <command>

commands:
  serve                 run the HTTPS server (migrates the database first)
  invite                print a single-use pairing invitation
  devices               list paired devices
  revoke <device-id>    revoke a device's bearer
  migrate               apply pending schema migrations (needs the configured
                        address free, so never under a running hub)
  backup --out <dir>    write a consistent snapshot of the database into <dir>

The configuration defaults to /etc/trackex-hub/config.toml.";

/// A parsed subcommand.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Help,
    Serve,
    Invite,
    Devices,
    Revoke { device_id: String },
    Migrate,
    Backup { out: PathBuf },
}

/// A parsed command line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invocation {
    pub config: PathBuf,
    pub command: Command,
}

/// Parses the arguments after the program name. `--config <path>` comes before the command.
pub fn parse<I: IntoIterator<Item = OsString>>(args: I) -> Result<Invocation, String> {
    let mut args = args.into_iter();
    let mut config = None;
    let name = loop {
        let Some(arg) = args.next() else {
            return Err("missing command".to_owned());
        };
        match arg.to_str() {
            Some("--config") => {
                if config.is_some() {
                    return Err("--config given twice".to_owned());
                }
                let path = args.next().ok_or("--config needs a path")?;
                config = Some(PathBuf::from(path));
            }
            Some("-h" | "--help" | "help") => {
                break "help".to_owned();
            }
            Some(name) => break name.to_owned(),
            None => return Err("command is not UTF-8".to_owned()),
        }
    };
    let rest: Vec<OsString> = args.collect();
    let command = match (name.as_str(), rest.as_slice()) {
        ("help", []) => Command::Help,
        ("serve", []) => Command::Serve,
        ("invite", []) => Command::Invite,
        ("devices", []) => Command::Devices,
        ("migrate", []) => Command::Migrate,
        ("revoke", [id]) => {
            let device_id = id.to_str().ok_or("device id is not UTF-8")?;
            if device_id.is_empty() || device_id.starts_with('-') {
                return Err(format!("invalid device id {device_id:?}"));
            }
            Command::Revoke {
                device_id: device_id.to_owned(),
            }
        }
        ("revoke", _) => return Err("revoke takes exactly one device id".to_owned()),
        ("backup", [flag, dir]) if flag == "--out" && !dir.is_empty() => Command::Backup {
            out: PathBuf::from(dir),
        },
        ("backup", _) => return Err("backup needs --out <dir>".to_owned()),
        ("help" | "serve" | "invite" | "devices" | "migrate", _) => {
            return Err(format!("{name} takes no arguments"));
        }
        _ => return Err(format!("unknown command {name:?}")),
    };
    Ok(Invocation {
        config: config.unwrap_or_else(|| PathBuf::from(DEFAULT_CONFIG)),
        command,
    })
}

/// A failed command, reported on stderr with exit status 1.
#[derive(Debug)]
pub struct CliError(pub String);

impl fmt::Display for CliError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for CliError {}

macro_rules! cli_error_from {
    ($($t:ty),*) => {$(
        impl From<$t> for CliError {
            fn from(e: $t) -> Self {
                Self(e.to_string())
            }
        }
    )*};
}

cli_error_from!(
    crate::config::ConfigError,
    crate::store::StoreError,
    backup::BackupError,
    tls::TlsError,
    rusqlite::Error,
    std::io::Error
);

/// Runs a parsed command; `Help` prints the usage and needs no config.
pub fn run(invocation: &Invocation) -> Result<(), CliError> {
    if invocation.command == Command::Help {
        println!("{USAGE}");
        return Ok(());
    }
    let config = Config::load(&invocation.config)
        .map_err(|e| CliError(format!("{}: {e}", invocation.config.display())))?;
    match &invocation.command {
        Command::Help => Ok(()),
        Command::Serve => serve(&config),
        Command::Invite => invite(&config),
        Command::Devices => devices(&config),
        Command::Revoke { device_id } => revoke(&config, device_id),
        Command::Migrate => migrate(&config),
        Command::Backup { out } => {
            let path = backup::snapshot_file(&config.database, out, now_ms())?;
            println!("{}", path.display());
            Ok(())
        }
    }
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// `YYYY-MM-DDTHH:MM:SSZ` for a UTC time in milliseconds.
fn iso_utc(ms: i64) -> String {
    let stamp = backup::utc_stamp(ms);
    format!(
        "{}-{}-{}T{}:{}:{}Z",
        &stamp[0..4],
        &stamp[4..6],
        &stamp[6..8],
        &stamp[9..11],
        &stamp[11..13],
        &stamp[13..15]
    )
}

/// Opens an existing database without creating or migrating it.
fn open_existing(database: &Path) -> Result<Connection, CliError> {
    let conn = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CliError(format!("cannot open {}: {e}", database.display())))?;
    // Wait for a running hub's writer instead of failing at once with SQLITE_BUSY.
    conn.busy_timeout(std::time::Duration::from_secs(5))?;
    Ok(conn)
}

/// Exclusive ownership of a database, held by `serve` for its whole run and by `migrate` while it
/// migrates, so a hub never changes the schema under another hub (an advisory `flock` on
/// `<database>.lock` beside the resolved database path, released when the process exits however
/// it ends).
#[derive(Debug)]
pub struct DatabaseLock {
    _file: File,
}

/// Takes [`DatabaseLock`] for `database`, failing at once when another process holds it.
///
/// The path is resolved first (symlinks and relative parts), so every alias of one database
/// shares one lock. The sidecar is opened read-only, which is enough for `flock`, so a sidecar
/// another user created (`migrate` run as root before the service starts) never stops the
/// service; when it is missing it is created and, where permitted, given the database's owner.
pub fn lock_database(database: &Path) -> Result<DatabaseLock, CliError> {
    let mut path = resolved_database(database)?.into_os_string();
    path.push(".lock");
    let path = PathBuf::from(path);
    let file = open_lock_file(&path, database)
        .map_err(|e| CliError(format!("cannot open {}: {e}", path.display())))?;
    match file.try_lock() {
        Ok(()) => Ok(DatabaseLock { _file: file }),
        Err(TryLockError::WouldBlock) => Err(CliError(format!(
            "{} is in use by another trackex-hub process",
            database.display()
        ))),
        Err(TryLockError::Error(e)) => {
            Err(CliError(format!("cannot lock {}: {e}", path.display())))
        }
    }
}

/// `database` with symlinks resolved; a database not created yet resolves its directory.
fn resolved_database(database: &Path) -> Result<PathBuf, CliError> {
    let failed =
        |e: std::io::Error| CliError(format!("cannot resolve {}: {e}", database.display()));
    match database.canonicalize() {
        Ok(path) => Ok(path),
        Err(e) if e.kind() == ErrorKind::NotFound => {
            let name = database.file_name().ok_or_else(|| failed(e))?;
            let dir = match database.parent() {
                Some(dir) if !dir.as_os_str().is_empty() => dir,
                _ => Path::new("."),
            };
            Ok(dir.canonicalize().map_err(failed)?.join(name))
        }
        Err(e) => Err(failed(e)),
    }
}

/// Opens the lock sidecar read-only, creating it first when it is missing.
fn open_lock_file(path: &Path, database: &Path) -> std::io::Result<File> {
    loop {
        match File::open(path) {
            Ok(file) => return Ok(file),
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        let mut create = OpenOptions::new();
        create.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut create, 0o644);
        match create.open(path) {
            Ok(file) => {
                give_to_database_owner(&file, database);
                return Ok(file);
            }
            // Another process created it between the two opens: open theirs.
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
    }
}

/// Best effort: a sidecar created by root (an offline `migrate`) goes to the owner of the
/// database, or of its directory before the database exists. Without privilege this is a no-op.
fn give_to_database_owner(file: &File, database: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let owner = std::fs::metadata(database)
            .or_else(|_| std::fs::metadata(database.parent().unwrap_or(Path::new("."))));
        if let (Ok(owner), Ok(mine)) = (owner, file.metadata())
            && (owner.uid(), owner.gid()) != (mine.uid(), mine.gid())
        {
            let _ = std::os::unix::fs::fchown(file, Some(owner.uid()), Some(owner.gid()));
        }
    }
    #[cfg(not(unix))]
    let _ = (file, database);
}

/// Reserves the configured listener for `migrate`. In the deploy shape (one unit, one port) the
/// port is the guard against a running hub from before [`DatabaseLock`], which takes no lock but
/// holds its address, so `migrate` refuses unless it can hold that address itself.
fn reserve_listener(bind: SocketAddr) -> Result<TcpListener, CliError> {
    TcpListener::bind(bind).map_err(|e| {
        CliError(format!(
            "cannot reserve {bind} ({e}); migrate needs the hub's configured address: \
             stop the running hub and make sure the address is present before migrating"
        ))
    })
}

fn migrate(config: &Config) -> Result<(), CliError> {
    let _lock = lock_database(&config.database)?;
    let _listener = reserve_listener(config.bind)?;
    let before = if config.database.exists() {
        migrations::version(&open_existing(&config.database)?)?
    } else {
        0
    };
    let store = Store::open(&config.database)?;
    let after = migrations::version(store.conn())?;
    println!(
        "applied {} migration(s); schema version {after}",
        after.saturating_sub(before)
    );
    Ok(())
}

fn devices(config: &Config) -> Result<(), CliError> {
    let conn = open_existing(&config.database)?;
    let mut stmt = conn.prepare(
        "SELECT device_id, name, created_ms, expires_ms, revoked_ms FROM devices ORDER BY created_ms",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, i64>(3)?,
            row.get::<_, Option<i64>>(4)?,
        ))
    })?;
    println!("device_id\tname\tpaired\texpires\tstatus");
    for row in rows {
        let (id, name, created, expires, revoked) = row?;
        let status = match revoked {
            Some(ms) => format!("revoked {}", iso_utc(ms)),
            None => "active".to_owned(),
        };
        println!(
            "{id}\t{name}\t{}\t{}\t{status}",
            iso_utc(created),
            iso_utc(expires)
        );
    }
    Ok(())
}

fn revoke(config: &Config, device_id: &str) -> Result<(), CliError> {
    let conn = open_existing(&config.database)?;
    let changed = conn.execute(
        "UPDATE devices SET revoked_ms = ?2 WHERE device_id = ?1 AND revoked_ms IS NULL",
        params![device_id, now_ms()],
    )?;
    if changed == 1 {
        println!("revoked {device_id}");
        return Ok(());
    }
    let revoked: Option<Option<i64>> = conn
        .query_row(
            "SELECT revoked_ms FROM devices WHERE device_id = ?1",
            [device_id],
            |row| row.get(0),
        )
        .optional()?;
    match revoked {
        Some(Some(ms)) => {
            println!("{device_id} was already revoked at {}", iso_utc(ms));
            Ok(())
        }
        _ => Err(CliError(format!("unknown device {device_id:?}"))),
    }
}

/// The URL devices use for a hub bound to `bind`.
fn hub_url(config: &Config) -> String {
    format!("https://{}", config.bind)
}

/// Prints one JSON line (`invitation.schema.json`): hub URL, certificate pin, a single-use code
/// stored only as its hash, and the code's expiry.
fn invite(config: &Config) -> Result<(), CliError> {
    let (cert, key) = tls::paths_for(&config.database);
    let identity = tls::load(&cert, &key)?;
    let conn = open_existing(&config.database)?;
    let code = token::new_secret();
    let now = now_ms();
    let expires = now.saturating_add(auth::INVITATION_LIFETIME_MS);
    invitations::insert_invitation(&conn, &token::sha256(code.as_bytes()), now, expires)?;
    // Every value is URL-safe, hex or a timestamp, so none needs JSON escaping.
    println!(
        r#"{{"hub_url":"{}","tls_pin":"{}","code":"{code}","expires_at":"{}"}}"#,
        hub_url(config),
        identity.pin(),
        auth::iso_utc_ms(expires)
    );
    Ok(())
}

/// How long `serve` waits between attempts to bind an address that is not present yet.
pub const BIND_RETRY: Duration = Duration::from_secs(2);

/// Binds `addr` with `bind`, retrying every `retry` while the address is not present on the host
/// (the WireGuard address can appear after the service starts); any other error is returned.
pub fn bind_when_available(
    addr: SocketAddr,
    retry: Duration,
    mut bind: impl FnMut(SocketAddr) -> std::io::Result<TcpListener>,
) -> Result<TcpListener, CliError> {
    let mut logged = false;
    loop {
        match bind(addr) {
            Ok(listener) => return Ok(listener),
            Err(e) if e.kind() == ErrorKind::AddrNotAvailable => {
                if !logged {
                    eprintln!(
                        "trackex-hub: {addr} is not available yet ({e}); retrying every {} s",
                        retry.as_secs()
                    );
                    logged = true;
                }
                std::thread::sleep(retry);
            }
            Err(e) => return Err(CliError(format!("cannot bind {addr}: {e}"))),
        }
    }
}

/// Takes the database, reserves the listener and checks TLS before the store is opened (and
/// migrated), so a failed start never changes the schema under a running hub.
fn serve(config: &Config) -> Result<(), CliError> {
    let _lock = lock_database(&config.database)?;
    let listener = bind_when_available(config.bind, BIND_RETRY, TcpListener::bind)?;
    let (cert, key) = tls::paths_for(&config.database);
    let identity = tls::load_or_create(&cert, &key, config.bind.ip())?;
    let tls_config = identity.server_config()?;
    drop(Store::open(&config.database)?);
    let runtime = tokio::runtime::Runtime::new()?;
    runtime.block_on(async {
        eprintln!(
            "trackex-hub: listening on {} (tls_pin {})",
            hub_url(config),
            identity.pin()
        );
        server::serve_tls(
            listener,
            tls_config,
            app_warming(config.database.clone()),
            shutdown_signal(),
        )
        .await?;
        Ok(())
    })
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        match signal(SignalKind::terminate()) {
            Ok(mut term) => {
                tokio::select! {
                    _ = term.recv() => {}
                    _ = tokio::signal::ctrl_c() => {}
                }
            }
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

/// The hub's routes plus `GET /readyz`, which checks the database at `database`.
pub fn app(database: PathBuf) -> Router {
    app_with(ApiState::new(database.clone()), database)
}

/// [`app`] with the background day geometry warmer started on a first pass, which builds what a
/// migration or an earlier run left cold; `serve` calls it inside its runtime after migrating.
fn app_warming(database: PathBuf) -> Router {
    let state = ApiState::new(database.clone());
    state.nudge_warmer(Vec::new());
    app_with(state, database)
}

/// [`app`] with explicit API state (tests pass a controllable clock).
pub fn app_with(state: ApiState, database: PathBuf) -> Router {
    server::router()
        .merge(
            Router::new()
                .route("/readyz", get(readyz))
                .with_state(Arc::new(database)),
        )
        .merge(api::router(state))
}

#[derive(Serialize)]
struct Ready {
    status: &'static str,
}

#[derive(Serialize)]
struct ErrorBody {
    error: ErrorDetail,
}

#[derive(Serialize)]
struct ErrorDetail {
    code: &'static str,
    message: String,
}

async fn readyz(State(database): State<Arc<PathBuf>>) -> Response {
    let checked = tokio::task::spawn_blocking(move || database_ready(&database)).await;
    match checked {
        Ok(Ok(())) => Json(Ready { status: "ready" }).into_response(),
        Ok(Err(error)) => {
            eprintln!("trackex-hub: readiness check failed: {error}");
            not_ready()
        }
        Err(error) => {
            eprintln!("trackex-hub: readiness task failed: {error}");
            not_ready()
        }
    }
}

fn not_ready() -> Response {
    (
        StatusCode::SERVICE_UNAVAILABLE,
        Json(ErrorBody {
            error: ErrorDetail {
                code: "not_ready",
                message: "database not ready".to_owned(),
            },
        }),
    )
        .into_response()
}

/// Ok when the database exists, is at this build's schema version and its points are readable.
pub fn database_ready(database: &Path) -> Result<(), String> {
    let conn = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| format!("database unavailable: {e}"))?;
    connection_ready(&conn)
}

/// The schema check of [`database_ready`] on an open connection, plus a bounded read of the
/// points table (at most one row, so a probe costs the same at any history size).
pub fn connection_ready(conn: &Connection) -> Result<(), String> {
    let version = migrations::version(conn).map_err(|e| format!("database unreadable: {e}"))?;
    if version != migrations::LATEST {
        return Err(format!(
            "database schema version {version}, this hub needs {}",
            migrations::LATEST
        ));
    }
    conn.query_row("SELECT EXISTS (SELECT 1 FROM points LIMIT 1)", [], |row| {
        row.get::<_, bool>(0)
    })
    .map_err(|e| format!("database unreadable: {e}"))?;
    Ok(())
}
