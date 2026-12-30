//! Command line: `trackex-hub [--config <path>] <command>`.
//!
//! Commands: `init`, `serve`, `invite [--qr] [--minutes <n>]`, `invite --cancel`, `status`, `devices`,
//! `revoke <device-id>`, `migrate`, `backup --out <dir> [--keep <n>]`,
//! `export --from <date> --to <date> [--out <file>]`, `new-identity --yes` and `--version`.
//! `serve` runs HTTPS with the hub's self-signed certificate (created on first start) and also
//! answers `GET /readyz` with database readiness.
//!
//! The commands packaging relies on: `init` (writes a LAN-mode config for a public install),
//! `serve`, `invite --qr` (or `invite --minutes 15` for an app that draws its own QR code from
//! the JSON line), `status` (one JSON line) and `--version`.

use std::ffi::OsString;
use std::fmt;
use std::fs::{File, OpenOptions, TryLockError};
use std::io::ErrorKind;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpListener};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde::Serialize;

use crate::api::{self, ApiState};
use crate::auth::{self, token};
use crate::config::{self, Config};
use crate::store::{Store, invitations, migrations};
use crate::{backup, server, tls};

mod export;
mod invitation_output;
#[cfg(unix)]
mod log_file;
mod recovery_commands;
#[cfg(unix)]
pub use log_file::{FileLog, LIMIT as LOG_LIMIT};
pub use recovery_commands::RecoveryCommand;

/// The configuration file read on Linux when `--config` is not given.
pub const DEFAULT_CONFIG: &str = "/etc/trackex-hub/config.toml";

/// The directory a per-user macOS install keeps its config, database and certificate in,
/// below the home directory.
pub const MACOS_DATA_DIR: &str = "Library/Application Support/Trackex Hub";

/// The port `init` configures when `--port` is not given.
pub const DEFAULT_PORT: u16 = 8443;

/// Longest `invite --minutes`.
pub const MAX_INVITE_MINUTES: u32 = 1440;

/// The platform's default configuration file: `~/Library/Application Support/Trackex
/// Hub/config.toml` on macOS; on Linux and other Unix systems the per-user one `setup` writes
/// (`~/.local/share/trackex-hub/config.toml`, or below `$XDG_DATA_HOME`) when it exists, else
/// `/etc/trackex-hub/config.toml` (the Debian package's).
pub fn default_config() -> PathBuf {
    if let Some(dir) = macos_data_dir() {
        return dir.join("config.toml");
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|home| home.is_absolute());
    let xdg = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|dir| dir.is_absolute());
    default_linux_config(home.as_deref(), xdg.as_deref(), Path::exists)
}

/// [`default_config`] on Linux: the per-user config below `home` when `exists` says it is there,
/// else [`DEFAULT_CONFIG`].
pub fn default_linux_config(
    home: Option<&Path>,
    xdg_data_home: Option<&Path>,
    exists: impl Fn(&Path) -> bool,
) -> PathBuf {
    home.map(|home| crate::setup::linux_data_dir(home, xdg_data_home).join("config.toml"))
        .filter(|path| exists(path))
        .unwrap_or_else(|| PathBuf::from(DEFAULT_CONFIG))
}

/// The platform's default database for `init`: [`config::DEFAULT_DATABASE`] on Linux,
/// `trackex.sqlite` in the macOS data directory on macOS.
pub fn default_database() -> PathBuf {
    match macos_data_dir() {
        Some(dir) => dir.join("trackex.sqlite"),
        None => PathBuf::from(config::DEFAULT_DATABASE),
    }
}

fn macos_data_dir() -> Option<PathBuf> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let home = std::env::var_os("HOME").filter(|home| !home.is_empty())?;
    Some(PathBuf::from(home).join(MACOS_DATA_DIR))
}

/// Usage text printed by `--help` and after a usage error.
pub const USAGE: &str = "usage: trackex-hub [--config <path>] <command>
       trackex-hub --version

Setup and uninstall use the per-user configuration and reject --config.

commands:
  setup [--port <n>] [--advertise-host <host>]
                        set the hub up for this user in one step: write a LAN config
                        if there is none, install and start the service (LaunchAgent
                        on macOS, systemd user service on Linux), wait until it is
                        ready and print a pairing QR code; safe to run again
  setup --uninstall [--delete-data]
                        stop and remove the service; the data stays unless
                        --delete-data
  init [--port <n>] [--advertise-host <host>] [--database <path>]
                        write a LAN config for private peers. Bind to a local
                        address when available. A host name or non-local address
                        uses a wildcard listener.
  serve                 run the HTTPS server (migrates the database first)
  invite [--qr] [--minutes <n>]
                        print a single-use pairing invitation; --qr also draws it
                        as a QR code for the phone's scanner (default expiry
                        60 minutes, 15 with --qr, at most 1440)
  invite --cancel       end every invitation that has not been used
  status                print the hub's state as one JSON line
  devices               list paired devices
  revoke <device-id>    revoke a device's bearer
  migrate               apply pending schema migrations (needs the configured
                        address free, so never under a running hub). A managed
                        ([recovery]) hub proves its history first and records
                        the upgrade as one witnessed revision; pairings stay
  backup --out <dir> [--keep <n>]
                        write a consistent snapshot of the database into <dir>; with
                        --keep, then delete the oldest snapshots there beyond <n>
  export --from <date> --to <date> [--out <file.gpx>]
                        write the days from one date to the other (YYYY-MM-DD) as
                        GPX 1.1 into a new file, private to you, or to standard
                        output without --out
  new-identity --yes    make a new certificate and key when one of them is lost for
                        good (every phone must pair again); refused while both exist
  recovery <command>   offline witnessed recovery. See `recovery help` for commands.
  remove-data --yes     delete the directory holding the config and the database
                        (the Mac app's layout), holding the hub's lock: refused
                        while a hub uses the database

The configuration defaults to ~/Library/Application Support/Trackex Hub/config.toml
on macOS; on Linux to ~/.local/share/trackex-hub/config.toml when setup wrote it,
else /etc/trackex-hub/config.toml.";

/// A parsed subcommand.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Help,
    Version,
    Init {
        port: u16,
        advertise_host: Option<String>,
        database: Option<PathBuf>,
    },
    Serve,
    Setup(crate::setup::SetupOptions),
    Uninstall {
        delete_data: bool,
    },
    Invite {
        qr: bool,
        minutes: Option<u32>,
    },
    CancelInvitations,
    Status,
    Devices,
    Revoke {
        device_id: String,
    },
    Migrate,
    Backup {
        out: PathBuf,
        keep: Option<usize>,
    },
    Export {
        from: String,
        to: String,
        out: Option<PathBuf>,
    },
    NewIdentity,
    Recovery(RecoveryCommand),
    RemoveData,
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
            Some("-V" | "--version" | "version") => {
                break "version".to_owned();
            }
            Some(name) => break name.to_owned(),
            None => return Err("command is not UTF-8".to_owned()),
        }
    };
    let rest: Vec<OsString> = args.collect();
    let command = match (name.as_str(), rest.as_slice()) {
        ("help", []) => Command::Help,
        ("version", []) => Command::Version,
        ("serve", []) => Command::Serve,
        ("invite", rest) => parse_invite(rest)?,
        ("init", rest) => parse_init(rest)?,
        ("setup", _) if config.is_some() => {
            return Err("--config cannot be used with setup".to_owned());
        }
        ("setup", rest) => parse_setup(rest)?,
        ("status", []) => Command::Status,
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
        ("backup", rest) => parse_backup(rest)?,
        ("export", rest) => export::parse(rest)?,
        ("new-identity", [flag]) if flag == "--yes" => Command::NewIdentity,
        ("new-identity", _) => return Err("new-identity needs --yes".to_owned()),
        ("recovery", rest) => Command::Recovery(RecoveryCommand::parse(rest)?),
        ("remove-data", [flag]) if flag == "--yes" => Command::RemoveData,
        ("remove-data", _) => return Err("remove-data needs --yes".to_owned()),
        ("help" | "version" | "serve" | "status" | "devices" | "migrate", _) => {
            return Err(format!("{name} takes no arguments"));
        }
        _ => return Err(format!("unknown command {name:?}")),
    };
    Ok(Invocation {
        config: config.unwrap_or_else(default_config),
        command,
    })
}

/// The value after a flag, as UTF-8.
fn flag_value<'a>(
    flag: &str,
    rest: &mut impl Iterator<Item = &'a OsString>,
) -> Result<&'a str, String> {
    rest.next()
        .ok_or_else(|| format!("{flag} needs a value"))?
        .to_str()
        .filter(|value| !value.is_empty() && !value.starts_with('-'))
        .ok_or_else(|| format!("{flag} needs a value"))
}

fn parse_backup(rest: &[OsString]) -> Result<Command, String> {
    let (mut out, mut keep) = (None, None);
    let mut args = rest.iter();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--out") if out.is_none() => {
                let dir = args.next().filter(|dir| !dir.is_empty());
                out = Some(PathBuf::from(dir.ok_or("--out needs a directory")?));
            }
            Some("--keep") if keep.is_none() => {
                let value = flag_value("--keep", &mut args)?;
                let value = value.parse::<usize>().ok().filter(|n| *n > 0);
                keep = Some(value.ok_or("--keep must be a number of snapshots, 1 or more")?);
            }
            _ => return Err(format!("backup does not take {arg:?}")),
        }
    }
    Ok(Command::Backup {
        out: out.ok_or("backup needs --out <dir>")?,
        keep,
    })
}

fn parse_invite(rest: &[OsString]) -> Result<Command, String> {
    if matches!(rest, [flag] if flag == "--cancel") {
        return Ok(Command::CancelInvitations);
    }
    let (mut qr, mut minutes) = (false, None);
    let mut args = rest.iter();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--qr") if !qr => qr = true,
            Some("--minutes") if minutes.is_none() => {
                let value = flag_value("--minutes", &mut args)?;
                let value = value
                    .parse::<u32>()
                    .ok()
                    .filter(|m| (1..=MAX_INVITE_MINUTES).contains(m))
                    .ok_or_else(|| {
                        format!("--minutes must be 1 to {MAX_INVITE_MINUTES}, not {value:?}")
                    })?;
                minutes = Some(value);
            }
            _ => return Err(format!("invite does not take {arg:?}")),
        }
    }
    Ok(Command::Invite { qr, minutes })
}

fn parse_setup(rest: &[OsString]) -> Result<Command, String> {
    if rest.first().and_then(|a| a.to_str()) == Some("--uninstall") {
        return match rest[1..]
            .iter()
            .map(|a| a.to_str())
            .collect::<Vec<_>>()
            .as_slice()
        {
            [] => Ok(Command::Uninstall { delete_data: false }),
            [Some("--delete-data")] => Ok(Command::Uninstall { delete_data: true }),
            _ => Err("setup --uninstall takes only --delete-data".to_owned()),
        };
    }
    match parse_init(rest) {
        Ok(Command::Init {
            port,
            advertise_host,
            database: None,
        }) => {
            let explicit_port = rest.iter().any(|a| a == "--port");
            Ok(Command::Setup(crate::setup::SetupOptions {
                port: explicit_port.then_some(port),
                advertise_host,
            }))
        }
        Ok(_) => Err("setup does not take --database".to_owned()),
        Err(e) => Err(e.replace("init does not take", "setup does not take")),
    }
}

fn parse_init(rest: &[OsString]) -> Result<Command, String> {
    let (mut port, mut advertise_host, mut database) = (None, None, None);
    let mut args = rest.iter();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--port") if port.is_none() => {
                let value = flag_value("--port", &mut args)?;
                port = Some(
                    value
                        .parse::<u16>()
                        .ok()
                        .filter(|p| *p != 0)
                        .ok_or_else(|| format!("--port must be 1 to 65535, not {value:?}"))?,
                );
            }
            Some("--advertise-host") if advertise_host.is_none() => {
                let value = flag_value("--advertise-host", &mut args)?;
                if !config::is_valid_host(value) {
                    return Err(format!(
                        "--advertise-host must be a host name or an IP address, not {value:?}"
                    ));
                }
                advertise_host = Some(config::normalise_host(value.to_owned()));
            }
            Some("--database") if database.is_none() => {
                database = Some(PathBuf::from(flag_value("--database", &mut args)?));
            }
            _ => return Err(format!("init does not take {arg:?}")),
        }
    }
    Ok(Command::Init {
        port: port.unwrap_or(DEFAULT_PORT),
        advertise_host,
        database,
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

/// Runs a parsed command; `Help`, `Version`, `Init` and `setup` need no existing config.
pub fn run(invocation: &Invocation) -> Result<(), CliError> {
    match &invocation.command {
        Command::Help => {
            println!("{USAGE}");
            return Ok(());
        }
        Command::Version => {
            println!("trackex-hub {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        Command::Init {
            port,
            advertise_host,
            database,
        } => {
            let host = match advertise_host {
                Some(host) => host.clone(),
                None => detect_lan_address()?.to_string(),
            };
            let bind = init_bind(&host, *port, is_local_address);
            // The config must name one file whatever directory a later command starts in.
            let database = std::path::absolute(database.clone().unwrap_or_else(default_database))?;
            return init(&invocation.config, bind, &host, &database);
        }
        Command::Setup(options) => {
            return crate::setup::run_setup(options, &mut crate::setup::RealSystem);
        }
        Command::Uninstall { delete_data } => {
            return crate::setup::run_uninstall(*delete_data, &mut crate::setup::RealSystem);
        }
        Command::RemoveData => return remove_data(&invocation.config),
        Command::Recovery(RecoveryCommand::Help) => {
            println!("{}", recovery_commands::USAGE);
            return Ok(());
        }
        _ => {}
    }
    let config = Config::load(&invocation.config).map_err(|e| {
        let next = match &e {
            config::ConfigError::Io(io) if io.kind() == ErrorKind::NotFound => {
                ". Run `trackex-hub setup` first, or name the config with --config <path>"
            }
            _ => "",
        };
        CliError(format!("{}: {e}{next}", invocation.config.display()))
    })?;
    if config.recovery.is_some()
        && !matches!(
            &invocation.command,
            Command::Serve
                | Command::Status
                | Command::Invite { .. }
                | Command::CancelInvitations
                | Command::NewIdentity
                | Command::Devices
                | Command::Revoke { .. }
                | Command::Migrate
                | Command::Export { .. }
                | Command::Recovery(_)
        )
    {
        return Err(CliError(
            "recovery-managed history is available only through verified serving operations"
                .to_owned(),
        ));
    }
    match &invocation.command {
        Command::Help
        | Command::Version
        | Command::Init { .. }
        | Command::Setup(_)
        | Command::Uninstall { .. }
        | Command::RemoveData => Ok(()),
        Command::Serve => serve(&config),
        Command::Recovery(command) => recovery_commands::run(&config, command),
        Command::Invite { qr, minutes } => invite(&config, *qr, *minutes),
        Command::CancelInvitations => cancel_invitations(&config),
        Command::NewIdentity => new_identity(&config),
        Command::Status => status(&invocation.config, &config),
        Command::Devices | Command::Revoke { .. } => {
            let _lock = match &config.recovery {
                None => None,
                Some(recovery) => Some(lock_grants(
                    &config,
                    recovery,
                    matches!(invocation.command, Command::Revoke { .. }),
                )?),
            };
            match &invocation.command {
                Command::Revoke { device_id } => match (&config.recovery, &_lock) {
                    (Some(recovery), Some(lock)) => {
                        managed_revoke(&config, recovery, lock, device_id)
                    }
                    _ => revoke(&config, device_id),
                },
                _ => devices(&config),
            }
        }
        Command::Migrate if config.recovery.is_some() => recovery_commands::migrate(&config),
        Command::Migrate => migrate(&config),
        Command::Backup { out, keep } => backup(&config, out, *keep),
        Command::Export { from, to, out } => export::run(&config, from, to, out.as_deref()),
    }
}

/// `backup --out <dir> [--keep <n>]`: the snapshot first, then the note `status` reads, then the older
/// snapshots, so a failure to delete one is reported but never costs the new snapshot.
fn backup(config: &Config, out: &Path, keep: Option<usize>) -> Result<(), CliError> {
    let now = now_ms();
    // Holds the snapshot directory's lock until the older copies are gone.
    let published = backup::publish_file(&config.database, out, now)?;
    println!("{}", published.path().display());
    if let Err(e) = write_backup_note(&config.database, now) {
        eprintln!("trackex-hub: status will not show this backup: {e}");
    }
    if let Some(keep) = keep {
        let live = resolved_database(&config.database)?;
        if live.parent() == Some(out.canonicalize()?.as_path())
            && live
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(is_snapshot_file)
        {
            // It is the hub's own database under a snapshot's name, so it would be counted and deleted.
            return Err(CliError(format!(
                "the snapshot was written, but no older one was removed: the hub's database {} is in \
                 that folder and has a snapshot's name; use another folder with --keep",
                live.display()
            )));
        }
        for old in published.prune(keep, true, &config.database)? {
            eprintln!("trackex-hub: removed older snapshot {}", old.display());
        }
    }
    Ok(())
}

/// Beside the database: when `backup` last succeeded, for `status`.
const LAST_BACKUP_FILE: &str = "last-backup";

/// Writes [`LAST_BACKUP_FILE`], unless the note or the staging file it is written through is the
/// database: a custom database can have either name.
fn write_backup_note(database: &Path, now: i64) -> Result<(), CliError> {
    let note = state_dir(database).join(LAST_BACKUP_FILE);
    let staging = state_dir(database).join(format!("{LAST_BACKUP_FILE}.new"));
    for destination in [&note, &staging] {
        if replaces_database(destination, database)? {
            return Err(CliError(format!(
                "{} is the hub's database, so no note is written there",
                destination.display()
            )));
        }
    }
    crate::setup::write_if_changed(&note, &iso_utc(now))?;
    Ok(())
}

/// Whether removing or renaming over the directory entry `destination` would take the database
/// away: it is the configured path, a link on the way from there, or the file at the end.
fn replaces_database(destination: &Path, database: &Path) -> std::io::Result<bool> {
    let taken = match std::fs::symlink_metadata(destination) {
        Ok(meta) => meta,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    let mut at = database.to_path_buf();
    // As many links as the system itself follows.
    for _ in 0..40 {
        let meta = std::fs::symlink_metadata(&at)?;
        #[cfg(unix)]
        let same = {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino()) == (taken.dev(), taken.ino())
        };
        #[cfg(not(unix))]
        let same = {
            let _ = &taken;
            at.canonicalize()? == destination.canonicalize()?
        };
        if same {
            return Ok(true);
        }
        if !meta.file_type().is_symlink() {
            break;
        }
        at = state_dir(&at).join(std::fs::read_link(&at)?);
    }
    Ok(false)
}

/// The time in [`LAST_BACKUP_FILE`], or `None` without a readable one.
fn last_backup(database: &Path) -> Option<String> {
    let text = std::fs::read_to_string(state_dir(database).join(LAST_BACKUP_FILE)).ok()?;
    let time = text.trim();
    (time.len() == "2026-01-01T00:00:00Z".len() && time.ends_with('Z')).then(|| time.to_owned())
}

/// `remove-data --yes`: deletes the directory that holds both the config and the database, under
/// the removal lock `serve` and `setup --uninstall --delete-data` share, so a hub any process
/// runs from it (the Mac app's LaunchAgent, or `serve` in a terminal) keeps its files: the
/// command refuses while one holds the lock. The Mac app's Delete Hub and Data runs it (issue #190).
///
/// A config the hub refuses still says where the history is, since a hub started before the edit may
/// run on it. Only when it names no database, or is not TOML at all, is the database taken to be the
/// default `trackex.sqlite` beside it, still locked. Only a directory holding nothing but a hub's
/// own files is removed, and never through a symbolic link, so a config placed in a shared folder
/// can never take that folder with it.
fn remove_data(config_path: &Path) -> Result<(), CliError> {
    let refuse = |why: String| CliError(format!("{why}, so nothing was deleted"));
    let given = config_path
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    if std::fs::symlink_metadata(given).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(refuse(format!("{} is a symbolic link", given.display())));
    }
    let dir = given
        .canonicalize()
        .map_err(|e| refuse(format!("cannot resolve the config's directory: {e}")))?;
    let config_text = std::fs::read_to_string(config_path).ok();
    if config_text.as_deref().is_some_and(config_mentions_recovery) {
        return Err(refuse(
            "the config names recovery-managed history".to_owned(),
        ));
    }
    let loaded = config_text.as_deref().map(Config::from_toml);
    let database = match loaded {
        Some(Ok(config)) => resolved_database(&config.database)?,
        Some(Err(e @ config::ConfigError::RelativeDatabase(_))) => {
            return Err(refuse(e.to_string()));
        }
        Some(Err(_)) => {
            let table = config_text
                .as_deref()
                .and_then(|text| text.parse::<toml::Table>().ok());
            match table.as_ref().and_then(|table| table.get("database")) {
                Some(named) => match named.as_str().map(Path::new) {
                    Some(path) if path.is_absolute() => resolved_database(path)?,
                    _ => {
                        return Err(refuse(
                            "the config's database is not an absolute path".to_owned(),
                        ));
                    }
                },
                None => dir.join("trackex.sqlite"),
            }
        }
        None => dir.join("trackex.sqlite"),
    };
    if database.parent() != Some(dir.as_path()) {
        return Err(refuse(format!(
            "the database {} is not beside the config in {}",
            database.display(),
            dir.display()
        )));
    }
    let home = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .and_then(|h| PathBuf::from(h).canonicalize().ok());
    if dir.components().count() < 4 || home.is_some_and(|h| h.starts_with(&dir)) {
        return Err(refuse(format!(
            "{} is not a hub's own directory",
            dir.display()
        )));
    }
    let _lock = match try_lock_database_for_removal(&database)? {
        LockAttempt::Locked(lock) => lock,
        LockAttempt::Busy(_) => {
            return Err(CliError(format!(
                "{} is in use by a running hub, so nothing was deleted; stop that hub first",
                database.display()
            )));
        }
    };
    // Checked under the lock, so what is removed is what was checked.
    let plan = removal_plan(&dir, config_path, &database)?.map_err(|other| {
        refuse(format!(
            "{} holds {other:?}, which is not the hub's",
            dir.display()
        ))
    })?;
    // One entry at a time and never recursively: what was not checked is never removed.
    let remove = |path: &Path, result: std::io::Result<()>| {
        result.map_err(|e| CliError(format!("cannot delete {}: {e}", path.display())))
    };
    for file in &plan.files {
        remove(file, std::fs::remove_file(file))?;
    }
    for staging in &plan.staging {
        remove(staging, std::fs::remove_dir(staging))?;
    }
    if let Some(snapshots) = &plan.snapshots {
        remove(snapshots, std::fs::remove_dir(snapshots))?;
    }
    remove(&dir, std::fs::remove_dir(&dir))?;
    println!("deleted {}", dir.display());
    Ok(())
}

/// Whether the config `text` names a recovery-managed history, in any way TOML can write the key
/// (`[recovery]`, `recovery.journal = ...`, `["recovery"]`), or by its look when it does not parse.
pub(crate) fn config_mentions_recovery(text: &str) -> bool {
    if let Ok(table) = text.parse::<toml::Table>() {
        return table.contains_key("recovery");
    }
    text.lines().any(|line| {
        let line = line.split('#').next().unwrap_or_default().trim();
        let table = line.trim_start_matches('[').trim_end_matches(']').trim();
        (line.starts_with('[') && (table == "recovery" || table.starts_with("recovery.")))
            || line
                .strip_prefix("recovery")
                .is_some_and(|rest| rest.trim_start().starts_with('='))
    })
}

/// What `remove-data` deletes: the hub's regular files, snapshot files included, and the
/// snapshot directory and abandoned `init` staging directories, which are emptied first.
struct RemovalPlan {
    files: Vec<PathBuf>,
    staging: Vec<PathBuf>,
    snapshots: Option<PathBuf>,
}

/// The files to delete from the hub directory `dir`, or the first entry that is not the hub's:
/// a regular file other than its config, the database with its SQLite sidecars and lock, the TLS
/// key, certificate (older ones moved aside too) and their lock, the note of the last backup, what
/// setup writes there (its lock on the config, its update marker, the system unit of its sudo fallback) and Finder's `.DS_Store`, or anything
/// in `pre-upgrade/` other than a regular snapshot file (or a snapshot's staging file and its
/// journal). The staging directory an interrupted `init` left is the hub's too
/// ([`abandoned_init_staging`]). Symbolic links and other directories are never the hub's, so a hub running from a
/// copy under `pre-upgrade/` keeps it; a `pre-upgrade` that is itself a link is only unlinked.
fn removal_plan(
    dir: &Path,
    config_path: &Path,
    database: &Path,
) -> Result<Result<RemovalPlan, String>, CliError> {
    let name = |p: &Path| p.file_name().map(|n| n.to_string_lossy().into_owned());
    let db = name(database).unwrap_or_default();
    let mut own: Vec<String> = ["-wal", "-shm", "-journal", ".lock"]
        .iter()
        .map(|suffix| format!("{db}{suffix}"))
        .collect();
    own.extend([
        db.clone(),
        tls::CERT_FILE.to_owned(),
        tls::KEY_FILE.to_owned(),
        tls::IDENTITY_LOCK_FILE.to_owned(),
        "service-update-pending".to_owned(),
        "service-update-pending.new".to_owned(),
        crate::setup::LINGER_MARKER.to_owned(),
        format!("{}.tmp", tls::CERT_FILE),
        format!("{}.tmp", tls::KEY_FILE),
        LAST_BACKUP_FILE.to_owned(),
        format!("{LAST_BACKUP_FILE}.new"),
        ".DS_Store".to_owned(),
    ]);
    own.extend(name(config_path));
    // A config write setup left half done, and the lock setup takes on the config.
    own.extend(name(config_path).map(|c| format!("{c}.new")));
    own.extend(name(config_path).map(|c| format!("{c}.lock")));
    let mut plan = RemovalPlan {
        files: Vec::new(),
        staging: Vec::new(),
        snapshots: None,
    };
    for (entry, file_type) in entries(dir)? {
        let path = dir.join(&entry);
        if entry == "pre-upgrade" && file_type.is_symlink() {
            // Snapshots kept elsewhere through a link: the link goes (`remove_file` unlinks it,
            // never what it leads to) and its target is never read.
            plan.files.push(path);
        } else if entry == "pre-upgrade" && file_type.is_dir() {
            for (snapshot, file_type) in entries(&path)? {
                if !(file_type.is_file()
                    && (is_snapshot_file(&snapshot) || snapshot == ".DS_Store"))
                {
                    return Ok(Err(format!("pre-upgrade/{snapshot}")));
                }
                plan.files.push(path.join(snapshot));
            }
            plan.snapshots = Some(path);
        } else if file_type.is_dir()
            && is_init_staging_name(&entry)
            && let Some(files) = abandoned_init_staging(&path, config_path)?
        {
            plan.files.extend(files);
            plan.staging.push(path);
        } else if file_type.is_file()
            && (own.contains(&entry)
                || tls::is_set_aside(&entry)
                || (entry.starts_with("trackex-hub-") && entry.ends_with(".service")))
        {
            plan.files.push(path);
        } else {
            return Ok(Err(entry));
        }
    }
    // The config goes last: a removal that fails halfway keeps it, so a rerun still knows the
    // database's name and finds the rest the hub's.
    let config = dir.join(name(config_path).unwrap_or_default());
    plan.files.sort_by_key(|f| *f == config);
    Ok(Ok(plan))
}

const INIT_STAGING_PREFIX: &str = ".trackex-config-";
const INIT_STAGING_SUFFIX: &str = ".tmp";

/// Whether `name` is one [`init`] gives its staging directory.
fn is_init_staging_name(name: &str) -> bool {
    name.strip_prefix(INIT_STAGING_PREFIX)
        .and_then(|name| name.strip_suffix(INIT_STAGING_SUFFIX))
        .is_some_and(|random| {
            random.len() == 16
                && random
                    .bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
        })
}

/// The files in the staging directory `dir` when an interrupted [`init`] left it: private, not
/// locked by a running `init`, and holding nothing but the `config` it was writing (all or the
/// start of it) and Finder's `.DS_Store`. `None` for anything else.
fn abandoned_init_staging(
    dir: &Path,
    config_path: &Path,
) -> Result<Option<Vec<PathBuf>>, CliError> {
    let failed = |e: std::io::Error| CliError(format!("cannot read {}: {e}", dir.display()));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let meta = std::fs::symlink_metadata(dir).map_err(failed)?;
        if meta.permissions().mode() & 0o077 != 0
            || File::open(dir).map_err(failed)?.try_lock().is_err()
        {
            return Ok(None);
        }
    }
    let mut files = Vec::new();
    for (entry, file_type) in entries(dir)? {
        let path = dir.join(&entry);
        let own = file_type.is_file()
            && (entry == ".DS_Store"
                || (entry == "config"
                    // Published already and only not yet unlinked, or cut short while written.
                    && (is_same_file(&path, config_path)
                        || is_init_config_start(&std::fs::read(&path).map_err(failed)?))));
        if !own {
            return Ok(None);
        }
        files.push(path);
    }
    Ok(Some(files))
}

fn is_same_file(a: &Path, b: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let identity = |path: &Path| std::fs::symlink_metadata(path).map(|m| (m.dev(), m.ino()));
        matches!((identity(a), identity(b)), (Ok(a), Ok(b)) if a == b)
    }
    #[cfg(not(unix))]
    {
        let _ = (a, b);
        false
    }
}

/// Whether `text` is the start of a config as [`InitConfig`] is written, up to the whole of it.
fn is_init_config_start(text: &[u8]) -> bool {
    const LINES: [&str; 5] = [
        "bind = \"",
        "lan = true\n",
        "advertise_host = ",
        "database = ",
        "backup_before_upgrade = true\n",
    ];
    let mut expected = LINES.iter();
    text.split_inclusive(|c| *c == b'\n').all(|line| {
        expected.next().is_some_and(|start| {
            let start = start.as_bytes();
            line.starts_with(start) || (!line.ends_with(b"\n") && start.starts_with(line))
        })
    })
}

/// The names and types (not followed through links) of the entries of `dir`.
fn entries(dir: &Path) -> Result<Vec<(String, std::fs::FileType)>, CliError> {
    let failed = |e: std::io::Error| CliError(format!("cannot read {}: {e}", dir.display()));
    std::fs::read_dir(dir)
        .map_err(failed)?
        .map(|entry| {
            let entry = entry.map_err(failed)?;
            let file_type = entry.file_type().map_err(failed)?;
            Ok((entry.file_name().to_string_lossy().into_owned(), file_type))
        })
        .collect()
}

/// A pre-upgrade snapshot's name (`trackex-YYYYMMDDTHHMMSSZ.sqlite`, [`backup::snapshot_name`]),
/// or the staging name a crashed snapshot leaves (`.<snapshot name>.<pid>-<n>.partial`), or that
/// staging file's rollback journal: `VACUUM INTO` journals its output, and a hub killed mid-write
/// leaves both. Only a staging name's journal counts, never another file's.
pub(crate) fn is_snapshot_file(name: &str) -> bool {
    if let Some(staged) = name.strip_suffix("-journal") {
        return staged.ends_with(".partial") && is_snapshot_file(staged);
    }
    let snapshot = |n: &str| {
        n.strip_prefix("trackex-")
            .and_then(|n| n.strip_suffix("Z.sqlite"))
            .is_some_and(|stamp| {
                let b = stamp.as_bytes();
                b.len() == 15
                    && b[8] == b'T'
                    && b.iter()
                        .enumerate()
                        .all(|(i, c)| i == 8 || c.is_ascii_digit())
            })
    };
    if let Some(staged) = name
        .strip_prefix('.')
        .and_then(|n| n.strip_suffix(".partial"))
        && let Some((snapshot_name, run)) = staged.rsplit_once('.')
    {
        return snapshot(snapshot_name)
            && run.split_once('-').is_some_and(|(pid, n)| {
                [pid, n]
                    .iter()
                    .all(|p| !p.is_empty() && p.bytes().all(|c| c.is_ascii_digit()))
            });
    }
    snapshot(name)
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

/// Under the database lock, check an existing file without creating or migrating it.
fn require_unenrolled_database(database: &Path) -> Result<(), CliError> {
    match std::fs::metadata(database) {
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    }
    let conn = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_secs(5))?;
    let has_table: bool = conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM main.sqlite_schema
                        WHERE type = 'table' AND name = 'recovery_state')",
        [],
        |row| row.get(0),
    )?;
    if has_table
        && conn.query_row(
            "SELECT EXISTS (SELECT 1 FROM main.recovery_state)",
            [],
            |row| row.get::<_, bool>(0),
        )?
    {
        return Err(CliError(
            "enrolled database requires a [recovery] section in the hub config".to_owned(),
        ));
    }
    Ok(())
}

/// Exclusive ownership of a database, held by `serve` for its whole run and by `migrate` while it
/// migrates, so a hub never changes the schema under another hub (an advisory `flock`, released
/// when the process exits however it ends). Two files are locked, the outer one first:
///
/// - `<database>.lock` beside the resolved database path (the original lock, which an older hub
///   also takes);
/// - an outer lock beside the database's directory, never inside it (see [`outer_lock_path`]),
///   so `setup --uninstall --delete-data` keeps one lock identity while it removes the tree.
///
/// The outer lock is skipped where it cannot be created (a root-owned parent such as `/var/lib`)
/// and by root, which never creates it; removal requires it.
#[derive(Debug)]
pub struct DatabaseLock {
    _files: Vec<File>,
    outer: Option<PathBuf>,
}

impl DatabaseLock {
    /// The outer lock file when it is held (resolved path).
    pub fn outer(&self) -> Option<&Path> {
        self.outer.as_deref()
    }
}

/// Takes [`DatabaseLock`] for `database`, failing at once when another process holds it.
///
/// The path is resolved first (symlinks and relative parts), so every alias of one database
/// shares one lock. The sidecar is opened read-only, which is enough for `flock`, so a sidecar
/// another user created (`migrate` run as root before the service starts) never stops the
/// service; when it is missing it is created and, where permitted, given the database's owner.
/// The outer lock described on [`DatabaseLock`] is taken too, where it can be.
pub fn lock_database(database: &Path) -> Result<DatabaseLock, CliError> {
    match try_lock_database(database)? {
        LockAttempt::Locked(lock) => Ok(lock),
        LockAttempt::Busy(_) => Err(in_use(database)),
    }
}

fn in_use(database: &Path) -> CliError {
    CliError(format!(
        "{} is in use by another trackex-hub process",
        database.display()
    ))
}

/// The outcome of [`try_lock_database`].
#[derive(Debug)]
pub enum LockAttempt {
    Locked(DatabaseLock),
    /// Another process holds the lock on this sidecar file.
    Busy(PathBuf),
}

/// [`lock_database`] that tells a held lock (with its sidecar path) apart from an error.
pub fn try_lock_database(database: &Path) -> Result<LockAttempt, CliError> {
    try_lock(database, false)
}

/// [`try_lock_database`] for removing the database's directory: the outer lock must be held too,
/// so a start or migration cannot take a replacement lock while the tree is being deleted.
pub fn try_lock_database_for_removal(database: &Path) -> Result<LockAttempt, CliError> {
    try_lock(database, true)
}

/// The outer lock of a database: a hidden file beside its directory, keyed by the directory and
/// database names so two databases never share it. The key is a hash over the raw name bytes
/// with the directory name's length in front (so `live-west` + `trackex.sqlite` and `live` +
/// `west-trackex.sqlite` differ); the names, shortened, are only there for a person reading the
/// directory. It is deliberately left behind by a removal: deleting it would let a process that
/// already opened it lock a file nobody else can see.
fn outer_lock_path(resolved: &Path) -> Option<PathBuf> {
    let dir = resolved.parent()?;
    let (dir_name, db_name) = (dir.file_name()?, resolved.file_name()?);
    let mut key = (dir_name.len() as u64).to_be_bytes().to_vec();
    key.extend_from_slice(&os_bytes(dir_name));
    key.extend_from_slice(&os_bytes(db_name));
    let key = token::hex(&token::sha256(&key)[..12]);
    let short =
        |name: &std::ffi::OsStr| name.to_string_lossy().chars().take(40).collect::<String>();
    Some(dir.parent()?.join(format!(
        ".{}-{}-{key}.lock",
        short(dir_name),
        short(db_name)
    )))
}

#[cfg(unix)]
fn os_bytes(name: &std::ffi::OsStr) -> Vec<u8> {
    std::os::unix::ffi::OsStrExt::as_bytes(name).to_vec()
}

#[cfg(not(unix))]
fn os_bytes(name: &std::ffi::OsStr) -> Vec<u8> {
    name.to_string_lossy().into_owned().into_bytes()
}

/// The outer lock file [`try_lock_database_for_removal`] takes for `database`, without creating
/// anything, so a caller can refuse a location before locking.
pub fn outer_lock_for(database: &Path) -> Result<Option<PathBuf>, CliError> {
    Ok(outer_lock_path(&resolved_database(database)?))
}

fn try_lock(database: &Path, removal: bool) -> Result<LockAttempt, CliError> {
    let resolved = resolved_database(database)?;
    let mut files = Vec::new();
    let mut outer_held = None;
    let mut take =
        |path: PathBuf, mode: Mode, is_outer: bool| -> Result<Option<PathBuf>, CliError> {
            match lock_sidecar(&path, database, mode)? {
                Grab::Held(file) => {
                    files.push(file);
                    if is_outer {
                        outer_held = Some(path);
                    }
                    Ok(None)
                }
                Grab::Busy => Ok(Some(path)),
                Grab::Absent => Ok(None),
            }
        };
    match outer_lock_path(&resolved) {
        Some(outer) => {
            let mode = if removal {
                Mode::Required
            } else {
                Mode::Optional { create: !is_root() }
            };
            if let Some(busy) = take(outer, mode, true)? {
                return Ok(LockAttempt::Busy(busy));
            }
        }
        None if removal => {
            return Err(CliError(format!(
                "{} has no directory to keep an outer lock beside",
                resolved.display()
            )));
        }
        None => {}
    }
    let mut sidecar = resolved.into_os_string();
    sidecar.push(".lock");
    if let Some(busy) = take(PathBuf::from(sidecar), Mode::Required, false)? {
        return Ok(LockAttempt::Busy(busy));
    }
    Ok(LockAttempt::Locked(DatabaseLock {
        _files: files,
        outer: outer_held,
    }))
}

/// A plain exclusive lock beside `path` (created when missing), for callers that guard something
/// other than a database and so need no outer lock.
pub fn lock_file(path: &Path) -> Result<DatabaseLock, CliError> {
    let mut sidecar = resolved_database(path)?.into_os_string();
    sidecar.push(".lock");
    let sidecar = PathBuf::from(sidecar);
    match lock_sidecar(&sidecar, path, Mode::Required)? {
        Grab::Held(file) => Ok(DatabaseLock {
            _files: vec![file],
            outer: None,
        }),
        Grab::Busy | Grab::Absent => Err(in_use(path)),
    }
}

/// What a lock file must do when it cannot be opened.
#[derive(Clone, Copy)]
enum Mode {
    /// Open or create it, or fail.
    Required,
    /// Skip it when it cannot be opened (and, without `create`, when it does not exist).
    Optional { create: bool },
}

enum Grab {
    Held(File),
    Busy,
    Absent,
}

/// Locks `path` without waiting. A failure of the lock itself is an error in both modes.
fn lock_sidecar(path: &Path, database: &Path, mode: Mode) -> Result<Grab, CliError> {
    let create = !matches!(mode, Mode::Optional { create: false });
    let file = match open_lock_file(path, database, create) {
        Ok(file) => file,
        Err(_) if matches!(mode, Mode::Optional { .. }) => return Ok(Grab::Absent),
        Err(e) => return Err(CliError(format!("cannot open {}: {e}", path.display()))),
    };
    match file.try_lock() {
        Ok(()) => Ok(Grab::Held(file)),
        Err(TryLockError::WouldBlock) => Ok(Grab::Busy),
        Err(TryLockError::Error(e)) => {
            Err(CliError(format!("cannot lock {}: {e}", path.display())))
        }
    }
}

fn is_root() -> bool {
    #[cfg(unix)]
    {
        // SAFETY: geteuid has no preconditions and cannot fail.
        unsafe { libc::geteuid() == 0 }
    }
    #[cfg(not(unix))]
    false
}

/// `database` with symlinks resolved; a database not created yet resolves its directory.
pub(crate) fn resolved_database(database: &Path) -> Result<PathBuf, CliError> {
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

/// Opens the lock sidecar read-only, creating it first when it is missing (and `create`).
fn open_lock_file(path: &Path, database: &Path, create: bool) -> std::io::Result<File> {
    loop {
        match File::open(path) {
            Ok(file) => return Ok(file),
            Err(e) if e.kind() == ErrorKind::NotFound && create => {}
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
            // Another process created it between the two opens: open theirs. A link to a
            // missing file also "exists" and cannot be opened, however often it is tried.
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                if is_dangling_link(path) {
                    return Err(std::io::Error::other("it is a link to a missing file"));
                }
            }
            Err(e) => return Err(e),
        }
    }
}

/// Whether `path` is a symbolic link that leads nowhere.
fn is_dangling_link(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_symlink())
        && std::fs::metadata(path).is_err_and(|e| e.kind() == ErrorKind::NotFound)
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

/// With `backup_before_upgrade`, snapshots an existing database that this build would migrate
/// into `pre-upgrade/` beside it, before anything changes it, and returns the snapshot for
/// [`prune_after_upgrade`]. Runs under [`DatabaseLock`].
fn backup_before_upgrade(config: &Config) -> Result<Option<PathBuf>, CliError> {
    if !config.backup_before_upgrade || !config.database.exists() {
        return Ok(None);
    }
    let version = migrations::version(&open_existing(&config.database)?)?;
    if version == 0 || version >= migrations::LATEST {
        return Ok(None);
    }
    let dir = match config.database.parent() {
        Some(dir) if !dir.as_os_str().is_empty() => dir.join("pre-upgrade"),
        _ => PathBuf::from("pre-upgrade"),
    };
    let owner = database_owner(&config.database);
    let mut published = None;
    let path = take_snapshot(
        &dir,
        &config.database,
        owner,
        &mut chown_to,
        &mut sync_directory,
        || {
            let taken = backup::publish_file(&config.database, &dir, now_ms())?;
            let path = taken.path().to_path_buf();
            published = Some(taken);
            Ok(path)
        },
    )?;
    eprintln!(
        "trackex-hub: schema version {version} will be migrated to {}; snapshot at {}",
        migrations::LATEST,
        path.display()
    );
    // Under the lock the snapshot was published with.
    if let Some(published) = published {
        report_removed(published.prune(PRE_UPGRADE_KEPT, false, &config.database)?);
    }
    Ok(Some(path))
}

fn report_removed(removed: Vec<PathBuf>) {
    for old in removed {
        eprintln!("trackex-hub: removed older snapshot {}", old.display());
    }
}

/// Once the migrations have succeeded, brings `pre-upgrade/` down to [`PRE_UPGRADE_KEPT`] beside
/// `snapshot`, the one this start took, never counting the database itself. The hub is upgraded
/// by then, so a snapshot that cannot be removed is only logged.
fn prune_after_upgrade(database: &Path, snapshot: Option<&Path>) {
    let Some(snapshot) = snapshot else { return };
    match backup::prune_sparing(
        state_dir(snapshot),
        PRE_UPGRADE_KEPT,
        snapshot,
        true,
        database,
    ) {
        Ok(removed) => report_removed(removed),
        Err(e) => eprintln!("trackex-hub: could not remove older snapshots: {e}"),
    }
}

/// Changes a file's owner through its descriptor; injected so ownership can be tested unprivileged.
type Chown<'a> = dyn FnMut(&File, (u32, u32)) -> std::io::Result<()> + 'a;

/// The uid and gid of the database, the identity the service runs as.
fn database_owner(database: &Path) -> Option<(u32, u32)> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(database).ok().map(|m| (m.uid(), m.gid()))
    }
    #[cfg(not(unix))]
    {
        let _ = database;
        None
    }
}

/// Changes `file`'s owner and group through its descriptor.
#[cfg(unix)]
fn chown_to(file: &File, owner: (u32, u32)) -> std::io::Result<()> {
    std::os::unix::fs::fchown(file, Some(owner.0), Some(owner.1))
}

#[cfg(not(unix))]
fn chown_to(_file: &File, _owner: (u32, u32)) -> std::io::Result<()> {
    Ok(())
}

/// Runs `snapshot` (which writes into `dir`) and hands what the run made to the database's owner.
/// The snapshot's own error is always the one returned. `pre-upgrade/` is created here, first, so
/// that a descriptor verified at creation exists for it: when the snapshot then fails (the disk
/// fills during `VACUUM INTO`), the empty directory goes to the owner through that descriptor,
/// because a root-owned 0700 directory would stop the service from staging its next snapshot
/// and so from starting. The new directory's own entry is synced before anything is written into
/// it: the snapshot syncs only what it creates itself.
fn take_snapshot(
    dir: &Path,
    database: &Path,
    owner: Option<(u32, u32)>,
    chown: &mut Chown,
    sync: &mut dyn FnMut(&Path) -> std::io::Result<()>,
    snapshot: impl FnOnce() -> Result<PathBuf, backup::BackupError>,
) -> Result<PathBuf, CliError> {
    let created = create_run_dir(dir);
    if created.is_some()
        && let Err(e) = sync(state_dir(dir))
    {
        // Gone again, so that the next start creates and syncs it rather than taking it as it is.
        if std::fs::remove_dir(dir).is_err() {
            let _ = hand_created_dir(created.as_ref(), owner, chown);
        }
        return Err(CliError(format!(
            "cannot make the new directory {} durable: {e}",
            dir.display()
        )));
    }
    let made = snapshot();
    let handed = if made.is_ok() {
        hand_run_files_to_owner(dir, created.is_some(), made.as_ref().ok(), database)
    } else {
        hand_created_dir(created.as_ref(), owner, chown)
    };
    let path = made?;
    handed?;
    Ok(path)
}

/// Makes the entries of `dir` durable.
fn sync_directory(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    File::open(dir)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = dir;
    Ok(())
}

/// Creates `dir` (private, 0700) when it does not exist and returns a descriptor opened without
/// following links and checked to be that very directory (same device and inode as the path, a
/// directory owned by this process). `None` when the directory already existed or cannot be
/// verified: the snapshot then reports any real problem itself.
#[cfg(unix)]
fn create_run_dir(dir: &Path) -> Option<File> {
    use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
    std::fs::DirBuilder::new().mode(0o700).create(dir).ok()?;
    let mut open = OpenOptions::new();
    open.read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY | libc::O_CLOEXEC);
    let file = open.open(dir).ok()?;
    let held = file.metadata().ok()?;
    let named = std::fs::symlink_metadata(dir).ok()?;
    // SAFETY: geteuid has no preconditions and cannot fail.
    let me = unsafe { libc::geteuid() };
    (held.is_dir() && held.uid() == me && (held.dev(), held.ino()) == (named.dev(), named.ino()))
        .then_some(file)
}

#[cfg(not(unix))]
fn create_run_dir(_dir: &Path) -> Option<File> {
    None
}

/// After a failed snapshot: hands the directory this run created to the database's owner through
/// its verified descriptor. A privileged failure is an error (the next start would fail), but
/// the caller reports the snapshot's error first.
fn hand_created_dir(
    created: Option<&File>,
    owner: Option<(u32, u32)>,
    chown: &mut Chown,
) -> Result<(), CliError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let (Some(dir), Some(owner)) = (created, owner) else {
            return Ok(());
        };
        let Ok(meta) = dir.metadata() else {
            return Ok(());
        };
        if (meta.uid(), meta.gid()) == owner {
            return Ok(());
        }
        // Without privilege the owner is already this process or cannot be changed.
        if let Err(e) = chown(dir, owner)
            && is_root()
        {
            return Err(CliError(format!(
                "cannot give the new pre-upgrade directory to the database's owner ({e}); the \
                 service could not make its next snapshot"
            )));
        }
    }
    #[cfg(not(unix))]
    let _ = (created, owner, chown);
    Ok(())
}

/// A privileged offline `migrate` creates `pre-upgrade/` and its snapshot as root, which would
/// leave the service (running as the database's owner) unable to stage the next required
/// snapshot, so the hub would exit before migrating. Hands the database's owner exactly what this
/// run made: the snapshot it just published, and `dir` when this run created it. Nothing else in
/// the directory is touched. Each is opened without following links, checked on the descriptor
/// (the right kind, owned by this process, a single link) and changed through that descriptor.
/// Without privilege the owner is already this process or cannot be changed, so a refused change
/// is ignored; a privileged one that fails is an error, since the next start would fail.
fn hand_run_files_to_owner(
    dir: &Path,
    dir_created: bool,
    snapshot: Option<&PathBuf>,
    database: &Path,
) -> Result<(), CliError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let Ok(owner) = std::fs::metadata(database) else {
            return Ok(());
        };
        let owner = (owner.uid(), owner.gid());
        let result = give_with(dir, dir_created, snapshot, owner, &mut |file| {
            std::os::unix::fs::fchown(file, Some(owner.0), Some(owner.1))
        });
        if let Err(e) = result
            && is_root()
        {
            return Err(e);
        }
        if !dir_created
            && is_root()
            && std::fs::metadata(dir).is_ok_and(|m| (m.uid(), m.gid()) != owner)
        {
            eprintln!(
                "trackex-hub: {} is not owned by the database's owner, so the service cannot make \
                 its next snapshot there; run chown on it",
                dir.display()
            );
        }
    }
    #[cfg(not(unix))]
    let _ = (dir, dir_created, snapshot, database);
    Ok(())
}

/// [`hand_run_files_to_owner`] with the ownership change injected, so the choice of what is
/// handed over can be tested without privilege. `owner` is the identity being given away to.
#[cfg(unix)]
fn give_with(
    dir: &Path,
    dir_created: bool,
    snapshot: Option<&PathBuf>,
    owner: (u32, u32),
    chown: &mut dyn FnMut(&File) -> std::io::Result<()>,
) -> Result<(), CliError> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    use std::os::unix::io::{AsRawFd, FromRawFd};
    // SAFETY: geteuid has no preconditions and cannot fail.
    let me = unsafe { libc::geteuid() };
    let fail = |what: &Path, e: std::io::Error| {
        CliError(format!(
            "cannot give {} to the database's owner ({e}); the service could not make its next \
             snapshot",
            what.display()
        ))
    };
    let mut open = OpenOptions::new();
    open.read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY | libc::O_CLOEXEC);
    let Ok(dir_fd) = open.open(dir) else {
        return Ok(());
    };
    let Ok(dir_meta) = dir_fd.metadata() else {
        return Ok(());
    };
    if !dir_meta.is_dir() {
        return Ok(());
    }
    let mut snapshot_found = false;
    let mut give = |file: &File, meta: &std::fs::Metadata, path: &Path| {
        if (meta.uid(), meta.gid()) == owner {
            return Ok(());
        }
        chown(file).map_err(|e| fail(path, e))
    };
    if let Some(snapshot) = snapshot
        && snapshot.parent() == Some(dir)
        && let Some(name) = snapshot.file_name()
        && let Ok(name) = std::ffi::CString::new(std::os::unix::ffi::OsStrExt::as_bytes(name))
    {
        // SAFETY: `dir_fd` is open for the whole call and `name` is a NUL-terminated name.
        let raw = unsafe {
            libc::openat(
                dir_fd.as_raw_fd(),
                name.as_ptr(),
                libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
            )
        };
        if raw >= 0 {
            // SAFETY: `raw` is a descriptor this call just opened and nothing else owns.
            let file = unsafe { File::from_raw_fd(raw) };
            if let Ok(meta) = file.metadata()
                && meta.is_file()
                && meta.nlink() == 1
                && meta.uid() == me
            {
                snapshot_found = true;
                give(&file, &meta, snapshot)?;
            }
        }
    }
    // The directory goes only together with the snapshot found inside the very descriptor being
    // changed, so a directory swapped in after creation (it would not hold this run's snapshot)
    // is left alone.
    if dir_created && snapshot_found && dir_meta.uid() == me {
        give(&dir_fd, &dir_meta, dir)?;
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod owner_tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    fn scratch(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("trackex-owner-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    fn write(path: &Path, text: &str) {
        std::fs::write(path, text).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }

    /// The files `give_with` handed over, by name, for an owner nobody here has.
    fn handed(dir: &Path, created: bool, snapshot: Option<&PathBuf>) -> Vec<String> {
        let mut names = Vec::new();
        give_with(
            dir,
            created,
            snapshot,
            (u32::MAX - 1, u32::MAX - 1),
            &mut |file| {
                let meta = file.metadata().unwrap();
                let found = std::fs::read_dir(dir)
                    .unwrap()
                    .flatten()
                    .find(|e| e.metadata().is_ok_and(|m| m.ino() == meta.ino()))
                    .map_or_else(
                        || "<dir>".to_owned(),
                        |e| e.file_name().to_string_lossy().into(),
                    );
                names.push(found);
                Ok(())
            },
        )
        .unwrap();
        names
    }

    /// Only the snapshot this run published is handed over: not a file already in the directory,
    /// not an older snapshot, and the directory only when this run created it.
    #[test]
    fn a_root_migration_hands_over_only_what_it_made() {
        let root = scratch("only");
        let dir = root.join("pre-upgrade");
        std::fs::create_dir(&dir).unwrap();
        write(&dir.join("restore-notes.txt"), "keep");
        write(&dir.join("trackex-20250101T000000Z.sqlite"), "older");
        let fresh = dir.join("trackex-20260101T000000Z.sqlite");
        write(&fresh, "fresh");

        assert_eq!(
            handed(&dir, false, Some(&fresh)),
            ["trackex-20260101T000000Z.sqlite"]
        );
        assert_eq!(
            handed(&dir, true, Some(&fresh)),
            ["trackex-20260101T000000Z.sqlite", "<dir>"]
        );
        assert!(handed(&dir, false, None).is_empty());
        // Without this run's snapshot in it, a "created" directory is not trusted either.
        assert!(handed(&dir, true, None).is_empty());
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// A snapshot with another name (a hard link into a separate backup directory) would change
    /// that name's inode too, so it is never handed over; nor is a link or a non-snapshot path.
    #[test]
    fn a_root_migration_never_hands_over_a_linked_file() {
        let root = scratch("links");
        let dir = root.join("pre-upgrade");
        std::fs::create_dir(&dir).unwrap();
        let fresh = dir.join("trackex-20260101T000000Z.sqlite");
        write(&fresh, "fresh");
        std::fs::hard_link(&fresh, root.join("other-backup.sqlite")).unwrap();
        assert!(handed(&dir, false, Some(&fresh)).is_empty());

        let target = root.join("elsewhere");
        write(&target, "x");
        let link = dir.join("trackex-20260102T000000Z.sqlite");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(handed(&dir, false, Some(&link)).is_empty());

        // A path outside the directory is not this run's snapshot.
        let stray = root.join("stray.sqlite");
        write(&stray, "x");
        assert!(handed(&dir, false, Some(&stray)).is_empty());

        // A linked directory is not walked at all, created or not.
        let linked = root.join("linked-dir");
        std::os::unix::fs::symlink(&dir, &linked).unwrap();
        assert!(handed(&linked, true, Some(&linked.join("x"))).is_empty());
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// A snapshot that fails after this run created `pre-upgrade/` (the disk fills during
    /// `VACUUM INTO`) still hands the new, empty directory to the database owner, through the
    /// descriptor verified at creation, and reports the snapshot's own error.
    #[test]
    fn a_failed_snapshot_hands_over_the_directory_this_run_created() {
        let root = scratch("failed");
        let dir = root.join("pre-upgrade");
        let database = root.join("trackex.sqlite");
        write(&database, "db");
        let owner = (u32::MAX - 1, u32::MAX - 1);
        let mut handed = Vec::new();
        let result = take_snapshot(
            &dir,
            &database,
            Some(owner),
            &mut |file, to| {
                let meta = file.metadata().unwrap();
                handed.push((meta.ino(), meta.is_dir(), to));
                Ok(())
            },
            &mut sync_directory,
            || {
                Err(backup::BackupError::Io(std::io::Error::other(
                    "no space left on device",
                )))
            },
        );
        let error = result.unwrap_err().to_string();
        assert!(error.contains("no space left"), "{error}");
        let ino = std::fs::metadata(&dir).unwrap().ino();
        assert_eq!(handed, [(ino, true, owner)]);
        assert_eq!(std::fs::metadata(&dir).unwrap().mode() & 0o777, 0o700);

        // A directory that was already there is not this run's to hand over.
        handed.clear();
        let result = take_snapshot(
            &dir,
            &database,
            Some(owner),
            &mut |file, to| {
                handed.push((file.metadata().unwrap().ino(), true, to));
                Ok(())
            },
            &mut sync_directory,
            || Err(backup::BackupError::Io(std::io::Error::other("again"))),
        );
        assert!(result.is_err());
        assert!(handed.is_empty(), "{handed:?}");
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// A new `pre-upgrade/` whose entry cannot be synced stops the upgrade before any snapshot,
    /// and is created and synced again by the next start. One already there is not synced.
    #[test]
    fn a_new_snapshot_directory_is_synced_into_its_parent() {
        let root = scratch("sync");
        let dir = root.join("pre-upgrade");
        let database = root.join("trackex.sqlite");
        write(&database, "db");
        let mut synced = Vec::new();
        let mut taken = 0;
        let mut run = |fail: bool| {
            take_snapshot(
                &dir,
                &database,
                None,
                &mut |_, _| Ok(()),
                &mut |parent| {
                    synced.push(parent.to_path_buf());
                    if fail {
                        Err(std::io::Error::other("injected sync failure"))
                    } else {
                        Ok(())
                    }
                },
                || {
                    taken += 1;
                    Ok(dir.join("trackex-20260101T000000Z.sqlite"))
                },
            )
        };

        let error = run(true).unwrap_err().to_string();
        assert!(error.contains("injected sync failure"), "{error}");
        assert!(!dir.exists());
        run(false).unwrap();
        run(true).unwrap();
        assert_eq!(synced, [root.clone(), root.clone()]);
        assert_eq!(taken, 2);
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// The identity the database is given to: another user and group as root, otherwise another
    /// group of the current user (the one change an ordinary user can make). `None` skips.
    fn other_owner() -> Option<(u32, u32)> {
        let (uid, gid) = unsafe { (libc::geteuid(), libc::getegid()) };
        if is_root() {
            return Some((4242, 4243));
        }
        let mut groups = [0 as libc::gid_t; 64];
        let n = unsafe { libc::getgroups(64, groups.as_mut_ptr()) };
        let n = usize::try_from(n).ok()?;
        groups[..n]
            .iter()
            .copied()
            .find(|g| *g != gid)
            .map(|g| (uid, g))
    }

    /// End to end with a real ownership change (root, or a user with a second group): the new
    /// snapshot and the new directory change, an old snapshot beside them does not, and the modes
    /// stay private.
    #[test]
    fn privileged_migration_hands_snapshots_to_the_database_owner() {
        let Some((uid, gid)) = other_owner() else {
            eprintln!("skipped: no other group to give files to");
            return;
        };
        let root = scratch("real");
        let dir = root.join("pre-upgrade");
        std::fs::create_dir(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        let database = root.join("trackex.sqlite");
        write(&database, "db");
        let older = dir.join("trackex-20250101T000000Z.sqlite");
        write(&older, "older");
        let fresh = dir.join("trackex-20260101T000000Z.sqlite");
        write(&fresh, "fresh");
        let initial = std::fs::metadata(&database).unwrap();
        let initial_owner = (initial.uid(), initial.gid());
        std::os::unix::fs::chown(&database, Some(uid), Some(gid)).unwrap();
        let actual = std::fs::metadata(&database).unwrap();
        let actual_owner = (actual.uid(), actual.gid());
        if actual_owner == initial_owner && actual_owner != (uid, gid) {
            eprintln!("skipped: fixture filesystem did not apply ownership change");
            std::fs::remove_dir_all(&root).unwrap();
            return;
        }
        assert_eq!(actual_owner, (uid, gid), "database fixture ownership");
        let before = std::fs::metadata(&older).unwrap().gid();

        hand_run_files_to_owner(&dir, true, Some(&fresh), &database).unwrap();

        for path in [&dir, &fresh] {
            let meta = std::fs::metadata(path).unwrap();
            assert_eq!((meta.uid(), meta.gid()), (uid, gid), "{}", path.display());
        }
        assert_eq!(std::fs::metadata(&older).unwrap().gid(), before);
        assert_eq!(std::fs::metadata(&dir).unwrap().mode() & 0o777, 0o700);
        assert_eq!(std::fs::metadata(&fresh).unwrap().mode() & 0o777, 0o600);
        std::fs::remove_dir_all(&root).unwrap();
    }
}

/// Pre-upgrade snapshots kept. While an upgrade keeps failing, the newest at each schema version it
/// has reached stays as well, so its retries neither fill the disk nor remove the way back.
pub const PRE_UPGRADE_KEPT: usize = 3;

fn migrate(config: &Config) -> Result<(), CliError> {
    check_private_state(&config.database)?;
    let _lock = lock_database(&config.database)?;
    require_unenrolled_database(&config.database)?;
    let _listener = reserve_listener(config.bind)?;
    let before = if config.database.exists() {
        migrations::version(&open_existing(&config.database)?)?
    } else {
        0
    };
    let snapshot = backup_before_upgrade(config)?;
    let store = Store::open(&config.database)?;
    prune_after_upgrade(&config.database, snapshot.as_deref());
    crate::store::scrub_logged(store.conn());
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
        "SELECT device_id, name, created_ms, expires_ms, revoked_ms, max_expires_ms,
                previous_valid_until_ms
         FROM devices ORDER BY created_ms",
    )?;
    let rows = stmt.query_map([], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, i64>(3)?,
            row.get::<_, Option<i64>>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, Option<i64>>(6)?,
        ))
    })?;
    println!("device_id\tname\tpaired\texpires\tstatus");
    let now = now_ms();
    for row in rows {
        let (id, name, created, expires, revoked, max_expires, grace_until) = row?;
        let status = match revoked {
            Some(ms) => format!("revoked {}", iso_utc(ms)),
            None if bearer_validity_ended(now, expires, max_expires, grace_until) => {
                "expired".to_owned()
            }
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

/// Whether no bearer of a pairing is valid at `now_ms`: the pairing's maximum lifetime is over, or
/// the current bearer has expired and no rotation grace period still honours the previous one
/// (the same rule as `store::auth::classify`).
fn bearer_validity_ended(
    now_ms: i64,
    expires_ms: i64,
    max_expires_ms: i64,
    grace_until_ms: Option<i64>,
) -> bool {
    now_ms >= max_expires_ms
        || (now_ms >= expires_ms && grace_until_ms.is_none_or(|until| now_ms >= until))
}

/// What a managed `devices` or `revoke` holds while it runs.
enum GrantLock {
    /// The hub is stopped: the database lock, as every offline command takes.
    Database { _held: DatabaseLock },
    /// The hub is serving: the witness lock each of its requests takes, so the revocation lands
    /// between two requests and the next one rechecks its bearer against it.
    Witness {
        _held: crate::recovery::witness::Witness,
    },
    /// The hub is serving and the command only reads.
    None,
}

/// How long a managed `revoke` waits for the serving hub's request in flight.
const WITNESS_WAIT: Duration = Duration::from_secs(10);

/// The lock a managed `devices` or `revoke` (`writes`) takes: the database lock when no hub runs,
/// else the serving hub's witness lock (for a revocation), waiting out a request in flight.
fn lock_grants(
    config: &Config,
    recovery: &crate::config::RecoveryConfig,
    writes: bool,
) -> Result<GrantLock, CliError> {
    match try_lock_database(&config.database)? {
        LockAttempt::Locked(lock) => return Ok(GrantLock::Database { _held: lock }),
        LockAttempt::Busy(_) if !writes => return Ok(GrantLock::None),
        LockAttempt::Busy(_) => {}
    }
    // The database is in use. The witness lock below is the serving hub's only if the configured
    // authority is the hub's own: a copy of it proves the database too, so the hub's lifelong
    // serving lock must be found held there (issue 272).
    match crate::recovery::witness::serving_held(&recovery.authority) {
        Ok(true) => {}
        Ok(false) => {
            return Err(CliError(format!(
                "{} is in use, but no serving hub holds the recovery authority {}: the config \
                 names a copy or another authority, so nothing was changed. Check that the \
                 config names the serving hub's authority",
                config.database.display(),
                recovery.authority.display()
            )));
        }
        Err(error) => {
            return Err(CliError(format!(
                "the recovery authority {} cannot be checked for a serving hub ({error}); \
                 nothing was changed",
                recovery.authority.display()
            )));
        }
    }
    let conn = open_existing(&config.database)?;
    let deadline = std::time::Instant::now() + WITNESS_WAIT;
    loop {
        match crate::recovery::witness::Witness::lock(&recovery.authority, &recovery.journal, &conn)
        {
            Ok(witness) => return Ok(GrantLock::Witness { _held: witness }),
            Err(_) if std::time::Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(error) => {
                return Err(CliError(format!(
                    "{} is in use by another trackex-hub process and its witness lock stayed \
                     held ({error}); try again",
                    config.database.display()
                )));
            }
        }
    }
}

/// A managed `revoke` under the lock [`lock_grants`] took. The database must first prove against
/// the configured authority: a config naming another authority would take a witness lock the
/// serving hub never holds and raise a record no admission reads (issue 271). The independent
/// credential record ([`crate::recovery::credentials`]) must be usable before the revocation
/// commits, and is raised after it; a failure there exits non-zero, since a volume rollback could
/// revive the device until the hub raises the record at its next admission.
fn managed_revoke(
    config: &Config,
    recovery: &crate::config::RecoveryConfig,
    lock: &GrantLock,
    device_id: &str,
) -> Result<(), CliError> {
    let mut conn = open_existing(&config.database)?;
    let owned;
    let witness = match lock {
        GrantLock::Witness { _held } => _held,
        _ => {
            owned = crate::recovery::witness::Witness::lock(
                &recovery.authority,
                &recovery.journal,
                &conn,
            )
            .and_then(|witness| witness.with_records(&recovery.deltas))
            .map_err(|e| CliError(format!("recovery witness unavailable: {e}")))?;
            &owned
        }
    };
    let head = witness.read(&mut conn).map_err(|e| {
        CliError(format!(
            "the database does not prove against the configured recovery authority {} ({e}); \
             nothing was revoked. Check that the config names the serving hub's authority",
            recovery.authority.display()
        ))
    })?;
    crate::recovery::credentials::check(&recovery.authority, &conn, &head).map_err(|e| {
        CliError(format!(
            "the independent credential record cannot be raised ({e}); nothing was revoked"
        ))
    })?;
    revoke(config, device_id)?;
    crate::recovery::credentials::check(&recovery.authority, &conn, &head).map_err(|e| {
        CliError(format!(
            "{device_id} is revoked, but the independent credential record was not raised \
             ({e}); the hub raises it when it next admits a request, and until then a volume \
             rollback could revive the device"
        ))
    })
}

fn revoke(config: &Config, device_id: &str) -> Result<(), CliError> {
    let conn = open_existing(&config.database)?;
    if crate::store::auth::revoke_device(&conn, device_id, now_ms())? {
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

/// The URL devices use: `advertise_host` (or the bind address) and the bind port.
fn hub_url(config: &Config) -> String {
    config.hub_url()
}

/// The invitation line (`invitation.schema.json`). Every value is a URL built from a validated
/// host, hex, URL-safe base64 or a timestamp, so none needs JSON escaping.
fn invitation_line(hub_url: &str, pin: &str, code: &str, expires_ms: i64) -> String {
    format!(
        r#"{{"hub_url":"{hub_url}","tls_pin":"{pin}","code":"{code}","expires_at":"{}"}}"#,
        auth::iso_utc_ms(expires_ms)
    )
}

/// The invitation's lifetime: `--minutes`, else 15 minutes for a QR code and an hour otherwise.
pub fn invitation_lifetime_ms(qr: bool, minutes: Option<u32>) -> i64 {
    match minutes {
        Some(minutes) => i64::from(minutes) * 60_000,
        None if qr => auth::QR_INVITATION_LIFETIME_MS,
        None => auth::INVITATION_LIFETIME_MS,
    }
}

/// A certificate pin as the phone shows it before pairing: upper-case byte pairs with spaces.
pub fn fingerprint(pin: &str) -> String {
    let pairs: Vec<String> = pin
        .to_ascii_uppercase()
        .as_bytes()
        .chunks(2)
        .map(|pair| String::from_utf8_lossy(pair).into_owned())
        .collect();
    pairs.join(" ")
}

/// On a managed hub, the witness lock with the history proved under it, which every command that
/// writes to the database holds.
fn prove_managed(
    config: &Config,
    conn: &mut Connection,
) -> Result<Option<crate::recovery::witness::Witness>, CliError> {
    let Some(recovery) = &config.recovery else {
        return Ok(None);
    };
    let witness =
        crate::recovery::witness::Witness::lock(&recovery.authority, &recovery.journal, conn)
            .map_err(recovery_commands::recovery_error)?;
    witness
        .read(conn)
        .map_err(recovery_commands::recovery_error)?;
    Ok(Some(witness))
}

/// `invite --cancel`: no code handed out so far can pair a device any more.
fn cancel_invitations(config: &Config) -> Result<(), CliError> {
    let mut conn = open_existing(&config.database)?;
    let _witness = prove_managed(config, &mut conn)?;
    let cancelled = invitations::cancel_unused(&conn, now_ms())?;
    println!("cancelled {cancelled} unused invitation(s)");
    Ok(())
}

/// Prints one JSON line (`invitation.schema.json`): hub URL, certificate pin, a single-use code
/// stored only as its hash, and the code's expiry. With `qr`, the same line is first drawn as a
/// QR code (the phone's scanner reads exactly that line); a terminal too narrow for it is
/// refused before any invitation is written. Stderr then gets the fingerprint to compare with the
/// phone's screen, and a note when the hub does not answer. A result that cannot be written is an
/// error that does not repeat it.
pub(crate) fn invite(config: &Config, qr: bool, minutes: Option<u32>) -> Result<(), CliError> {
    let (cert, key) = tls::paths_for(&config.database);
    let identity = tls::load(&cert, &key)?;
    let mut conn = open_existing(&config.database)?;
    // Asked before the witness lock is taken, which a managed hub's own answer needs.
    let port = ask_port(config, Some(&identity.pin()));
    let _witness = prove_managed(config, &mut conn)?;
    let code = token::new_secret();
    let now = now_ms();
    let expires = now.saturating_add(invitation_lifetime_ms(qr, minutes));
    let line = invitation_line(&hub_url(config), &identity.pin(), &code, expires);
    let drawing = if qr {
        let terminal = std::io::IsTerminal::is_terminal(&std::io::stdout());
        let columns = terminal.then(terminal_columns).flatten();
        Some(invitation_drawing(&line, terminal, columns)?)
    } else {
        None
    };
    invitations::insert_invitation(&conn, &token::sha256(code.as_bytes()), now, expires)?;
    if let Some(drawing) = drawing {
        invitation_output::write(&mut invitation_output::stdout(), &drawing)?;
        eprintln!(
            "trackex-hub: scan with trackex on the phone; single use, expires {}",
            auth::iso_utc_ms(expires)
        );
    }
    invitation_output::write(&mut invitation_output::stdout(), &line)?;
    eprintln!(
        "trackex-hub: certificate fingerprint {}",
        fingerprint(&identity.pin())
    );
    if port != Port::Ready {
        eprintln!(
            "trackex-hub: note: no ready hub answers at {} now, and the phone cannot pair until one \
             does; start the hub, and see `trackex-hub status`",
            probe_address(config.bind)
        );
    }
    Ok(())
}

/// Modules of quiet zone the QR drawing keeps on each side.
const QR_QUIET_ZONE: usize = 4;

#[cfg(test)]
thread_local! {
    /// QR codes constructed on this thread.
    static QR_CODES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

fn qr_code(line: &str) -> Result<qrcode::QrCode, CliError> {
    #[cfg(test)]
    QR_CODES.set(QR_CODES.get() + 1);
    qrcode::QrCode::with_error_correction_level(line.as_bytes(), qrcode::EcLevel::M)
        .map_err(|e| CliError(format!("cannot draw the QR code: {e}")))
}

/// Terminal columns the QR drawing of `line` needs (one column per module, quiet zone included).
pub fn qr_width(line: &str) -> Result<usize, CliError> {
    Ok(qr_columns(&qr_code(line)?))
}

fn qr_columns(code: &qrcode::QrCode) -> usize {
    code.width() + 2 * QR_QUIET_ZONE
}

/// The drawing `invite --qr` prints, refused when `columns` is too narrow for it.
fn invitation_drawing(line: &str, ansi: bool, columns: Option<usize>) -> Result<String, CliError> {
    let code = qr_code(line)?;
    check_qr_fits(qr_columns(&code), columns)?;
    Ok(qr_draw(&code, ansi))
}

/// Refuses a QR code wider than a terminal of `columns` (unknown: not checked).
pub fn check_qr_fits(width: usize, columns: Option<usize>) -> Result<(), CliError> {
    match columns {
        Some(columns) if columns < width => Err(CliError(format!(
            "the terminal is {columns} columns wide and the QR code needs {width}: widen it, \
             or run `trackex-hub invite` and paste the line on the phone"
        ))),
        _ => Ok(()),
    }
}

/// `line` as a QR code drawn with half-block characters, two modules per character row. On a
/// terminal every row is drawn black on white with ANSI colours, so it scans the same on dark
/// and light themes; otherwise it is plain text, dark modules as blocks.
pub fn qr_text(line: &str, ansi: bool) -> Result<String, CliError> {
    Ok(qr_draw(&qr_code(line)?, ansi))
}

fn qr_draw(code: &qrcode::QrCode, ansi: bool) -> String {
    use qrcode::render::unicode::Dense1x2;
    let drawing = code
        .render::<Dense1x2>()
        .quiet_zone(true)
        .dark_color(Dense1x2::Dark)
        .light_color(Dense1x2::Light)
        .build();
    if !ansi {
        return drawing;
    }
    drawing
        .lines()
        .map(|row| format!("\x1b[30;107m{row}\x1b[0m"))
        .collect::<Vec<_>>()
        .join("\n")
}

/// The terminal's width from `COLUMNS`, or from the terminal itself on Unix.
fn terminal_columns() -> Option<usize> {
    if let Some(columns) = std::env::var("COLUMNS")
        .ok()
        .and_then(|c| c.trim().parse::<usize>().ok())
        .filter(|c| *c > 0)
    {
        return Some(columns);
    }
    tty_columns()
}

#[cfg(unix)]
fn tty_columns() -> Option<usize> {
    use std::os::fd::AsRawFd;
    let stdout = std::io::stdout();
    let mut size = libc::winsize {
        ws_row: 0,
        ws_col: 0,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // SAFETY: TIOCGWINSZ writes one `winsize` into `size`, which lives for the whole call; the
    // descriptor is stdout's, held open by the `stdout` handle.
    let status = unsafe { libc::ioctl(stdout.as_raw_fd(), libc::TIOCGWINSZ, &raw mut size) };
    (status == 0 && size.ws_col > 0).then_some(usize::from(size.ws_col))
}

#[cfg(not(unix))]
fn tty_columns() -> Option<usize> {
    None
}

/// This machine's address on its LAN: the source address the system would use for a route
/// towards the internet (a UDP `connect` sends nothing), accepted only when it is private.
pub fn detect_lan_address() -> Result<std::net::IpAddr, CliError> {
    let failed = || {
        CliError(
            "cannot find this machine's LAN address: pass --advertise-host <host name or address>"
                .to_owned(),
        )
    };
    let socket = std::net::UdpSocket::bind("0.0.0.0:0").map_err(|_| failed())?;
    socket.connect("192.0.2.1:9").map_err(|_| failed())?;
    let ip = socket.local_addr().map_err(|_| failed())?.ip();
    if ip.is_loopback() || !config::is_allowed_bind(ip) {
        return Err(failed());
    }
    Ok(ip)
}

/// Whether `ip` is an address of this machine (a UDP socket can be bound to it; nothing listens
/// or is sent).
pub fn is_local_address(ip: IpAddr) -> bool {
    std::net::UdpSocket::bind(SocketAddr::new(ip, 0)).is_ok()
}

/// The listener `init` writes for the advertised `host`: the address itself when it is a private
/// or loopback address of this machine (`is_local`), so nothing outside it is even accepted;
/// otherwise all interfaces of the address's family (a host name, or an address the machine
/// does not hold, such as a Docker host's address seen from the container: IPv4 for a name).
pub fn init_bind(host: &str, port: u16, is_local: impl Fn(IpAddr) -> bool) -> SocketAddr {
    match host.parse::<IpAddr>().map(|ip| ip.to_canonical()) {
        Ok(ip) if config::is_allowed_bind(ip) && is_local(ip) => SocketAddr::new(ip, port),
        Ok(IpAddr::V6(_)) => SocketAddr::from((Ipv6Addr::UNSPECIFIED, port)),
        _ => SocketAddr::from((Ipv4Addr::UNSPECIFIED, port)),
    }
}

/// The warning `serve` prints for a LAN-mode listener on all interfaces: the peer filter sees
/// only the immediate peer, so a proxy or a Docker port published on every host address would
/// pass internet traffic as a private source.
pub fn wildcard_warning(config: &Config) -> Option<String> {
    (config.lan && config.bind.ip().is_unspecified()).then(|| {
        format!(
            "listening on all interfaces ({}); only the source address protects the hub. Never put \
             a TCP or HTTP proxy in front of it, publish a Docker port only on a private host \
             address, or bind the LAN address itself",
            config.bind
        )
    })
}

/// Creates `dir` (and missing parents) private to the user (0700, whatever the umask); an
/// existing directory is left as it is.
pub(crate) fn create_private_dir(dir: &Path) -> Result<(), CliError> {
    let failed = |e: std::io::Error| CliError(format!("cannot create {}: {e}", dir.display()));
    if dir.is_dir() {
        return Ok(());
    }
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(dir).map_err(failed)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).map_err(failed)?;
    }
    Ok(())
}

/// The directory holding `database`.
fn state_dir(database: &Path) -> &Path {
    match database.parent() {
        Some(dir) if !dir.as_os_str().is_empty() => dir,
        _ => Path::new("."),
    }
}

/// Refuses a state directory or database that other users can open: the database holds the
/// location history and the bearer rotation secret.
pub fn check_private_state(database: &Path) -> Result<(), CliError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let dir = state_dir(database);
        for (path, private, fix) in [(dir, 0o700, "chmod 700"), (database, 0o600, "chmod 600")] {
            let mode = match std::fs::metadata(path) {
                Ok(meta) => meta.permissions().mode() & 0o777,
                Err(e) if e.kind() == ErrorKind::NotFound => continue,
                Err(e) => return Err(CliError(format!("cannot read {}: {e}", path.display()))),
            };
            if mode & 0o077 != 0 {
                return Err(CliError(format!(
                    "refusing to start: {} is open to other users (mode {mode:03o}) and the \
                     database holds the location history; run {fix} '{}' (mode {private:03o})",
                    path.display(),
                    path.display()
                )));
            }
        }
    }
    #[cfg(not(unix))]
    let _ = database;
    Ok(())
}

/// The TOML `init` writes.
#[derive(Serialize)]
struct InitConfig<'a> {
    bind: String,
    lan: bool,
    advertise_host: &'a str,
    database: &'a str,
    backup_before_upgrade: bool,
}

/// Writes a LAN-mode config for a public install at `path` (never over an existing file), with
/// the config and database directories created private to the user. The TLS identity is created
/// by the first `serve`.
pub fn init(path: &Path, bind: SocketAddr, host: &str, database: &Path) -> Result<(), CliError> {
    let database_text = database
        .to_str()
        .ok_or_else(|| CliError(format!("{} is not UTF-8", database.display())))?;
    let text = toml::to_string(&InitConfig {
        bind: bind.to_string(),
        lan: true,
        advertise_host: host,
        database: database_text,
        backup_before_upgrade: true,
    })
    .map_err(|e| CliError(format!("cannot write the config: {e}")))?;
    let config = Config::from_toml(&text)?;
    if path.exists() {
        return Err(already_exists(path));
    }
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        create_private_dir(dir)?;
    }
    create_private_dir(state_dir(&config.database))?;
    check_private_state(&config.database)?;
    let stage_dir = path.with_file_name(format!(
        "{INIT_STAGING_PREFIX}{}{INIT_STAGING_SUFFIX}",
        token::hex(&token::random_bytes::<8>())
    ));
    let write_error = |e| CliError(format!("cannot write {}: {e}", path.display()));
    let mut directory = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut directory, 0o700);
    directory.create(&stage_dir).map_err(write_error)?;
    // Held until this returns, so `remove-data` never takes a directory in use for an abandoned one.
    let mut _in_use: Option<File> = None;
    let staged = stage_dir.join("config");
    let published = (|| -> std::io::Result<()> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&stage_dir, std::fs::Permissions::from_mode(0o700))?;
            let held = File::open(&stage_dir)?;
            held.lock()?;
            _in_use = Some(held);
        }
        // The private directory protects the file until publication while preserving the umask.
        let mut file = File::create_new(&staged)?;
        std::io::Write::write_all(&mut file, text.as_bytes())?;
        file.sync_all()?;
        std::fs::hard_link(&staged, path)
    })();
    let _ = std::fs::remove_file(&staged);
    let _ = std::fs::remove_dir(&stage_dir);
    published.map_err(|e| match e.kind() {
        ErrorKind::AlreadyExists => already_exists(path),
        _ => write_error(e),
    })?;
    println!("wrote {}", path.display());
    println!("hub address for phones: {}", config.hub_url());
    if let Some(warning) = wildcard_warning(&config) {
        println!("note: {warning}");
    }
    println!(
        "next: trackex-hub --config '{}' serve, then in another terminal \
         trackex-hub --config '{}' invite --qr",
        path.display(),
        path.display()
    );
    Ok(())
}

fn already_exists(path: &Path) -> CliError {
    CliError(format!(
        "{} already exists; init never replaces a config",
        path.display()
    ))
}

/// `status` output: one JSON line.
#[derive(Serialize)]
struct Status {
    version: &'static str,
    config: String,
    database: String,
    hub_url: String,
    lan: bool,
    /// Whether this hub answers `GET /readyz` on its port with the certificate phones pin, as `setup`
    /// asks it, and the database is at the current schema. The Mac menu app words this as "answering".
    running: bool,
    /// See [`port_state`].
    state: &'static str,
    schema_version: Option<u32>,
    schema_latest: u32,
    tls_pin: Option<String>,
    /// Whether the certificate names the advertised host (null without a certificate).
    certificate_names_host: Option<bool>,
    devices_active: Option<u64>,
    /// When `trackex-hub backup` last wrote a snapshot of this database (null when it never did,
    /// and on a managed hub).
    last_backup: Option<String>,
}

/// What answers on the hub's port.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Port {
    /// Nothing accepts a connection.
    Closed,
    /// Something accepts one and then says nothing in time, or there is no certificate to know the
    /// hub by yet: `serve` holds its port while it starts and migrates.
    Silent,
    /// Something that does not hold the hub's certificate.
    Foreign,
    /// The hub, which is not ready to serve history.
    NotReady,
    Ready,
}

/// How long the hub may take to answer [`ask_port`].
const ANSWER_LIMIT: Duration = Duration::from_secs(if cfg!(test) { 2 } else { 10 });

/// Asks the configured port for `/readyz`, trusting only the certificate with `pin`: an open port
/// alone can be another program's.
fn ask_port(config: &Config, pin: Option<&str>) -> Port {
    let address = probe_address(config.bind);
    let Ok(stream) = std::net::TcpStream::connect_timeout(&address, Duration::from_secs(1)) else {
        return Port::Closed;
    };
    let Some(pin) = pin else { return Port::Silent };
    let deadline = std::time::Instant::now() + ANSWER_LIMIT;
    // The request goes over the connection that showed the port to be open.
    match crate::setup::readyz_over(address, pin, deadline, |_| Ok(stream)) {
        Ok(line) if line.split_whitespace().nth(1) == Some("200") => Port::Ready,
        Ok(_) => Port::NotReady,
        Err(e) if matches!(e.kind(), ErrorKind::TimedOut | ErrorKind::WouldBlock) => Port::Silent,
        Err(_) => Port::Foreign,
    }
}

/// `status`'s word for what answers on the port, given whether the database is `behind` this build's
/// schema: "stopped", "migrating" (the port is held and the schema is behind), "no_answer" (held, and
/// silent: a hub that is starting, or another program), "port_taken" (another program answers),
/// "not_ready" (the hub answers but serves no history) or "running".
fn port_state(port: Port, behind: bool) -> &'static str {
    match port {
        Port::Closed => "stopped",
        Port::Foreign => "port_taken",
        Port::NotReady => "not_ready",
        Port::Silent | Port::Ready if behind => "migrating",
        Port::Silent => "no_answer",
        Port::Ready => "running",
    }
}

/// The loopback address of the bind address's family for an all-interfaces bind, else the bind.
pub(crate) fn probe_address(bind: SocketAddr) -> SocketAddr {
    match bind.ip() {
        std::net::IpAddr::V4(v4) if v4.is_unspecified() => {
            SocketAddr::from((std::net::Ipv4Addr::LOCALHOST, bind.port()))
        }
        std::net::IpAddr::V6(v6) if v6.is_unspecified() => {
            SocketAddr::from((std::net::Ipv6Addr::LOCALHOST, bind.port()))
        }
        _ => bind,
    }
}

/// Prints the hub's state as one JSON line. It takes no lock and changes nothing, so it is
/// safe beside a running hub: `running` is the hub's own answer on the configured port.
fn status(path: &Path, config: &Config) -> Result<(), CliError> {
    let (cert, key) = tls::paths_for(&config.database);
    let identity = cert.exists().then(|| tls::load(&cert, &key)).transpose()?;
    let pin = identity.as_ref().map(tls::Identity::pin);
    let port = ask_port(config, pin.as_deref());
    // A managed database is opened only under the witness lock: status (the container
    // healthcheck) reports what the hub answers and leaves it alone.
    let (schema_version, devices_active) = if config.recovery.is_none() && config.database.exists()
    {
        let conn = Connection::open_with_flags(
            &config.database,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .map_err(|e| CliError(format!("cannot open {}: {e}", config.database.display())))?;
        conn.busy_timeout(Duration::from_secs(5))?;
        let version = migrations::version(&conn)?;
        let active = conn
            .query_row(
                "SELECT count(*) FROM devices WHERE revoked_ms IS NULL",
                [],
                |row| row.get::<_, i64>(0),
            )
            .optional()
            .ok()
            .flatten()
            .and_then(|n| u64::try_from(n).ok());
        (Some(version), active)
    } else {
        (None, None)
    };
    // An unread schema (managed recovery, no database yet) is not held against the hub.
    let state = port_state(port, schema_version.is_some_and(|v| v < migrations::LATEST));
    let report = Status {
        version: env!("CARGO_PKG_VERSION"),
        config: path.display().to_string(),
        database: config.database.display().to_string(),
        hub_url: hub_url(config),
        lan: config.lan,
        running: state == "running",
        state,
        schema_version,
        schema_latest: migrations::LATEST,
        tls_pin: pin,
        certificate_names_host: identity.as_ref().map(|i| i.names_host(&config.host())),
        devices_active,
        // A note from before enrolment says nothing about a managed hub's snapshots.
        last_backup: config
            .recovery
            .is_none()
            .then(|| last_backup(&config.database))
            .flatten(),
    };
    let line = serde_json::to_string(&report)
        .map_err(|e| CliError(format!("cannot write the status: {e}")))?;
    println!("{line}");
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

/// How long `serve` keeps waiting for another process to release the database before it gives up
/// on the upgrade. SQLite's own busy timeout is 5 s; a backup tool or an operator's shell holding
/// the write lock for longer should delay the upgrade, not end the service.
const UPGRADE_WAIT: Duration = Duration::from_secs(120);

/// Opens the store, trying again while another writer holds the database, until `limit` passes.
fn open_waiting_for_writer(
    database: &Path,
    limit: Duration,
) -> Result<Store, crate::store::StoreError> {
    let started = std::time::Instant::now();
    loop {
        match Store::open(database) {
            Err(crate::store::StoreError::Sqlite(rusqlite::Error::SqliteFailure(error, _)))
                if error.code == rusqlite::ErrorCode::DatabaseBusy && started.elapsed() < limit => {
            }
            other => return other,
        }
    }
}

/// Whether a device paired with this database may still pin the hub's certificate: one that is not
/// revoked and whose pairing has not reached its end.
fn has_paired_device(database: &Path) -> Result<bool, CliError> {
    if !database.try_exists()? {
        return Ok(false);
    }
    let conn = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_secs(5))?;
    let migrated: bool = conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND name = 'devices')",
        [],
        |row| row.get(0),
    )?;
    Ok(migrated
        && conn.query_row(
            "SELECT EXISTS (SELECT 1 FROM devices WHERE revoked_ms IS NULL AND max_expires_ms > ?1)",
            [now_ms()],
            |row| row.get::<_, bool>(0),
        )?)
}

/// `new-identity --yes`: the owner accepts that the certificate or its key is gone. Refused while a hub
/// uses the database, and while both files exist.
fn new_identity(config: &Config) -> Result<(), CliError> {
    check_private_state(&config.database)?;
    let _lock = lock_database(&config.database)?;
    let (cert, key) = tls::paths_for(&config.database);
    let identity = tls::replace(&cert, &key, &config.certificate_names())?;
    // The lock on the pair too: the hub's own user cannot start without opening it.
    let pair_lock = state_dir(&config.database).join(tls::IDENTITY_LOCK_FILE);
    for file in [&cert, &key, &pair_lock] {
        give_to_database_owner(&File::open(file)?, &config.database);
    }
    println!(
        "made a new certificate {} (fingerprint {}); start the hub and pair every phone again",
        cert.display(),
        fingerprint(&identity.pin())
    );
    Ok(())
}

/// Takes the database, reserves the listener and checks TLS before the store is opened (and
/// migrated), so a failed start never changes the schema under a running hub.
fn serve(config: &Config) -> Result<(), CliError> {
    check_private_state(&config.database)?;
    if let Some(warning) = wildcard_warning(config) {
        eprintln!("trackex-hub: {warning}");
    }
    let _lock = lock_database(&config.database)?;
    if config.recovery.is_none() {
        require_unenrolled_database(&config.database)?;
    }
    // A managed hub also holds a lock in its authority root while it serves, which `revoke` looks
    // for so it never acts under a copy of the authority. An authority the hub cannot lock is
    // reported by the recovery proof below and holds history; only a second hub is refused here.
    let _serving = match &config.recovery {
        Some(recovery) => match crate::recovery::witness::hold_serving(&recovery.authority) {
            Ok(lock) => Some(lock),
            Err(error) if error.to_string().contains("another hub") => {
                return Err(CliError(format!(
                    "the recovery authority {} is already served by another trackex-hub \
                     process",
                    recovery.authority.display()
                )));
            }
            Err(error) => {
                eprintln!("trackex-hub: no serving lock on the recovery authority: {error}");
                None
            }
        },
        None => None,
    };
    let listener = bind_when_available(config.bind, BIND_RETRY, TcpListener::bind)?;
    let (cert, key) = tls::paths_for(&config.database);
    let names = config.certificate_names();
    let new = !cert.try_exists()?;
    let pinned = new && has_paired_device(&config.database)?;
    let identity = tls::load_or_create_unless_pinned(&cert, &key, &names, pinned)?;
    let tls_config = identity.server_config();
    if new {
        eprintln!(
            "trackex-hub: made a new certificate {}; phones pin it, so keep a copy of it and of its \
             key",
            cert.display()
        );
    }
    if let Some(host) = &config.advertise_host
        && !identity.names_host(host)
    {
        eprintln!(
            "trackex-hub: the certificate does not name advertise_host {host}; phones pin the \
             certificate itself, so pairing still works (a new certificate would change the pin \
             and every phone would have to pair again)"
        );
    }
    if config.recovery.is_none() {
        let snapshot = backup_before_upgrade(config)?;
        drop(open_waiting_for_writer(&config.database, UPGRADE_WAIT)?);
        prune_after_upgrade(&config.database, snapshot.as_deref());
    }
    let recovery = config
        .recovery
        .clone()
        .map(|recovery| api::recovery_gate::RecoveryGate::new(config.database.clone(), recovery));
    if let Some(gate) = &recovery {
        // A revision interrupted before the last stop is settled with the offline proofs; a
        // failed proof is logged and the history stays held (503) until an operator acts.
        // A history enrolled under the retired version 1 digest is refused outright, with the
        // offline re-enrolment path, rather than served as an unexplained hold.
        let legacy = || CliError(crate::recovery::LEGACY_DIGEST_HELP.to_owned());
        match gate.settle_interrupted() {
            Ok(settlement) => api::recovery_gate::log_settlement(settlement.as_ref()),
            Err(error) if crate::recovery::is_legacy_digest(&error) => return Err(legacy()),
            Err(error) => eprintln!("trackex-hub: interrupted revision held: {error}"),
        }
        match gate.open_check() {
            Ok(()) => {}
            Err(error) if crate::recovery::is_legacy_digest(&error) => return Err(legacy()),
            Err(error) => eprintln!("trackex-hub: history held: {error}"),
        }
    }
    let peers = server::Peers::for_config(config);
    let runtime = tokio::runtime::Runtime::new()?;
    runtime.block_on(async {
        eprintln!(
            "trackex-hub: listening on {} (tls_pin {}){}",
            hub_url(config),
            identity.pin(),
            if config.filters_peers() {
                ", LAN mode: private source addresses only"
            } else {
                ""
            }
        );
        server::serve_tls(
            listener,
            tls_config,
            peers,
            app_warming(config.database.clone(), recovery),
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

/// [`app`] with a first warming pass. The managed router admits the warmer through its gate.
fn app_warming(database: PathBuf, recovery: Option<api::recovery_gate::RecoveryGate>) -> Router {
    let state = ApiState::new(database.clone());
    if recovery.is_none() {
        state.nudge_warmer(Vec::new());
        state.scrub_in_background();
    }
    app_configured(state, database, recovery)
}

/// [`app`] with explicit API state (tests pass a controllable clock).
pub fn app_with(state: ApiState, database: PathBuf) -> Router {
    app_configured(state, database, None)
}

fn app_configured(
    state: ApiState,
    database: PathBuf,
    recovery: Option<api::recovery_gate::RecoveryGate>,
) -> Router {
    server::router()
        .merge(
            Router::new()
                .route("/readyz", get(readyz))
                .with_state(Arc::new(ReadyState {
                    database,
                    recovery: recovery.clone(),
                })),
        )
        .merge(match recovery {
            Some(gate) => api::managed_router(state, gate),
            None => api::router(state),
        })
}

struct ReadyState {
    database: PathBuf,
    recovery: Option<api::recovery_gate::RecoveryGate>,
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

async fn readyz(State(state): State<Arc<ReadyState>>) -> Response {
    if let Some(gate) = &state.recovery {
        return if gate.ready().await {
            Json(Ready { status: "ready" }).into_response()
        } else {
            not_ready()
        };
    }
    let database = state.database.clone();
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

#[cfg(test)]
#[path = "cli_tests.rs"]
mod cli_tests;

#[cfg(test)]
mod remove_data_tests {
    use super::*;
    #[test]
    fn cli_remove_data_recognises_only_snapshot_names() {
        assert!(is_snapshot_file("trackex-20260101T000000Z.sqlite"));
        assert!(is_snapshot_file(&crate::backup::snapshot_name(
            1_781_434_800_000
        )));
        assert!(is_snapshot_file(
            ".trackex-20260101T000000Z.sqlite.123-4.partial"
        ));
        // Round 2 verify: a snapshot killed mid-VACUUM leaves its staging file's journal too.
        assert!(is_snapshot_file(
            ".trackex-20260101T000000Z.sqlite.123-4.partial-journal"
        ));
        for name in [
            "trackex-20260101T000000Z.sqlite-journal",
            "trackex.sqlite-journal",
            "notes-journal",
            ".trackex-20260101T000000Z.sqlite.12-.partial-journal",
            ".trackex-20260101T000000Z.sqlite.123-4.partial-journal-journal",
            ".trackex-20260101T000000Z.sqlite.123-4.partial-wal",
            "trackex.sqlite",
            "trackex-20260101T000000Z.sqlite-wal",
            "trackex-20260101X000000Z.sqlite",
            "trackex-2026010T000000Z.sqlite",
            ".trackex-20260101T000000Z.sqlite.partial",
            ".trackex-20260101T000000Z.sqlite.12-.partial",
            "recovery",
        ] {
            assert!(!is_snapshot_file(name), "{name}");
        }
    }
}
