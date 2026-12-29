//! `trackex-hub setup`: one command for a person at a computer. It writes a LAN config when none
//! exists, installs the hub as a per-user service (a LaunchAgent on macOS, a systemd user service
//! on Linux), starts it, waits for `GET /readyz` and prints a pairing QR code. Running it again
//! changes nothing that is already right, and restarts the hub only when its service definition
//! changed: the definition names the program's path, version and a fingerprint of the binary and
//! the config, so a `pipx upgrade` or an edited port restarts the hub. `setup --uninstall` removes
//! the service and keeps the data unless `--delete-data`, which first checks that every directory
//! it would remove is the hub's own, two or more levels inside the home folder and not behind a
//! symlink, then takes the hub's own
//! database lock (and an outer lock kept beside the data directory) and keeps both while the data
//! is deleted.
//!
//! The macOS service is the one the Trackex Hub menu-bar app installs (same label, data directory
//! and logs), so a computer runs one hub whichever way it was installed. One owner rule on both
//! sides: the service belongs to the copy of the hub its definition runs while that program still
//! exists. `setup` refuses a service another copy runs, and the app leaves a service `setup`
//! installed alone (`HubService.foreignOwner`); either takes over a definition whose program is
//! gone.

use std::io::{ErrorKind, Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{WebPkiSupportedAlgorithms, aws_lc_rs};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, SignatureScheme, StreamOwned};

use crate::auth::token;
use crate::cli::{self, CliError, LockAttempt};
use crate::config::{self, Config};
use crate::tls;

/// The launchd label, shared with the Mac app (`HubEnvironment.defaultLabel`).
pub const LAUNCHD_LABEL: &str = "com.magrathean.trackex.hub";

/// The keep-awake wrapper the Mac app can put before the hub in `ProgramArguments`.
const CAFFEINATE: &str = "/usr/bin/caffeinate";

/// The systemd user unit's name.
pub const SYSTEMD_UNIT: &str = "trackex-hub.service";

/// How long `setup` waits for the started hub to answer `/readyz`.
pub const READY_TIMEOUT: Duration = Duration::from_secs(90);

/// The data directory below `~/.local/share` (or `$XDG_DATA_HOME`) on Linux.
pub const LINUX_DATA_DIR: &str = "trackex-hub";

/// The operating systems `setup` installs a service on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Os {
    MacOs,
    Linux,
}

impl Os {
    /// This build's operating system, if `setup` supports it.
    pub fn current() -> Option<Self> {
        if cfg!(target_os = "macos") {
            Some(Self::MacOs)
        } else if cfg!(target_os = "linux") {
            Some(Self::Linux)
        } else {
            None
        }
    }
}

/// The user `setup` installs for.
#[derive(Debug, Clone)]
pub struct Host {
    pub os: Os,
    pub home: PathBuf,
    /// `$XDG_DATA_HOME` and `$XDG_CONFIG_HOME` when set to absolute paths (Linux only).
    pub xdg_data_home: Option<PathBuf>,
    pub xdg_config_home: Option<PathBuf>,
    pub uid: u32,
    pub user: String,
}

impl Host {
    /// The current user, from the environment.
    pub fn current() -> Result<Self, CliError> {
        let os = Os::current().ok_or_else(|| {
            CliError("setup supports macOS and Linux (WSL2 included) only".to_owned())
        })?;
        let home = std::env::var_os("HOME")
            .filter(|h| Path::new(h).is_absolute())
            .map(PathBuf::from)
            .ok_or_else(|| CliError("setup needs HOME set to an absolute path".to_owned()))?;
        let absolute = |key: &str| {
            std::env::var_os(key)
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
        };
        let uid = current_uid();
        let user = std::env::var("USER")
            .ok()
            .filter(|u| !u.is_empty())
            .unwrap_or_else(|| uid.to_string());
        Ok(Self {
            os,
            home,
            xdg_data_home: absolute("XDG_DATA_HOME"),
            xdg_config_home: absolute("XDG_CONFIG_HOME"),
            uid,
            user,
        })
    }
}

#[cfg(unix)]
fn current_uid() -> u32 {
    // SAFETY: getuid has no preconditions and cannot fail.
    unsafe { libc::getuid() }
}

#[cfg(not(unix))]
fn current_uid() -> u32 {
    0
}

/// Where a per-user install keeps its files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    pub os: Os,
    /// Holds the config, the database, the certificate and its key (mode 0700).
    pub data_dir: PathBuf,
    pub config: PathBuf,
    pub database: PathBuf,
    /// The LaunchAgent plist or the systemd user unit.
    pub service_file: PathBuf,
    /// macOS: the hub's stdout and stderr logs (systemd keeps them in the journal).
    pub log_dir: Option<PathBuf>,
    /// Linux: where the sudo fallback's system unit is installed ([`SYSTEM_UNIT_DIR`]).
    pub system_unit_dir: PathBuf,
}

impl Layout {
    pub fn for_host(host: &Host) -> Self {
        match host.os {
            Os::MacOs => {
                let library = host.home.join("Library");
                let data_dir = host.home.join(cli::MACOS_DATA_DIR);
                Self {
                    os: host.os,
                    config: data_dir.join("config.toml"),
                    database: data_dir.join("trackex.sqlite"),
                    data_dir,
                    service_file: library
                        .join("LaunchAgents")
                        .join(format!("{LAUNCHD_LABEL}.plist")),
                    log_dir: Some(library.join("Logs/Trackex Hub")),
                    system_unit_dir: PathBuf::from(SYSTEM_UNIT_DIR),
                }
            }
            Os::Linux => {
                let data_dir = linux_data_dir(&host.home, host.xdg_data_home.as_deref());
                let config_home = host
                    .xdg_config_home
                    .clone()
                    .unwrap_or_else(|| host.home.join(".config"));
                Self {
                    os: host.os,
                    config: data_dir.join("config.toml"),
                    database: data_dir.join("trackex.sqlite"),
                    data_dir,
                    service_file: config_home.join("systemd/user").join(SYSTEMD_UNIT),
                    log_dir: None,
                    system_unit_dir: PathBuf::from(SYSTEM_UNIT_DIR),
                }
            }
        }
    }
}

/// The per-user Linux data directory: `$XDG_DATA_HOME/trackex-hub`, else
/// `~/.local/share/trackex-hub`.
pub fn linux_data_dir(home: &Path, xdg_data_home: Option<&Path>) -> PathBuf {
    xdg_data_home
        .map_or_else(|| home.join(".local/share"), Path::to_path_buf)
        .join(LINUX_DATA_DIR)
}

/// `text` escaped for XML character data.
fn xml(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

#[cfg(test)]
thread_local! {
    /// Files fingerprinted on this thread.
    static FINGERPRINTS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// The first 16 hex digits of the SHA-256 of `path`'s bytes, or `none` when it cannot be read.
fn file_fingerprint(path: &Path) -> String {
    #[cfg(test)]
    FINGERPRINTS.set(FINGERPRINTS.get() + 1);
    std::fs::read(path).map_or_else(
        |_| "none".to_owned(),
        |bytes| token::hex(&token::sha256(&bytes))[..16].to_owned(),
    )
}

/// The header line both service definitions carry: the version and fingerprints of the binary
/// and the config, so a rebuilt or upgraded binary at the same path, or an edited config (a new
/// port), changes the definition and `setup` restarts the hub.
fn definition_header(exe: &Path, layout: &Layout) -> String {
    format!(
        "trackex-hub {} (binary {}, config {}), written by `trackex-hub setup`; \
         `trackex-hub setup --uninstall` removes it.",
        env!("CARGO_PKG_VERSION"),
        file_fingerprint(exe),
        file_fingerprint(&layout.config),
    )
}

/// The LaunchAgent: the keys the Mac app writes (`HubService.propertyList`) apart from its
/// `AssociatedBundleIdentifiers`. Neither side rewrites the other's definition while its program
/// exists (see the module comment). The comment names the version, so an upgrade rewrites and
/// restarts.
pub fn launch_agent_plist(exe: &Path, layout: &Layout) -> String {
    let logs = layout.log_dir.clone().unwrap_or_default();
    let args = [
        exe.display().to_string(),
        "--config".to_owned(),
        layout.config.display().to_string(),
        "serve".to_owned(),
    ];
    let args = args
        .iter()
        .map(|a| format!("\t\t<string>{}</string>\n", xml(a)))
        .collect::<String>();
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- {header} -->
<plist version="1.0">
<dict>
	<key>ExitTimeOut</key>
	<integer>30</integer>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>Label</key>
	<string>{LAUNCHD_LABEL}</string>
	<key>ProcessType</key>
	<string>Standard</string>
	<key>ProgramArguments</key>
	<array>
{args}	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>{err}</string>
	<key>StandardOutPath</key>
	<string>{out}</string>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>Umask</key>
	<integer>63</integer>
</dict>
</plist>
"#,
        header = xml(&definition_header(exe, layout)),
        err = xml(&logs.join("hub.err.log").display().to_string()),
        out = xml(&logs.join("hub.out.log").display().to_string()),
    )
}

/// One systemd command-line word, double-quoted with `\`, `"`, `%` and `$` escaped.
pub fn systemd_quote(word: &str) -> String {
    let mut quoted = String::from("\"");
    for c in word.chars() {
        match c {
            '\\' => quoted.push_str("\\\\"),
            '"' => quoted.push_str("\\\""),
            '%' => quoted.push_str("%%"),
            '$' => quoted.push_str("$$"),
            c => quoted.push(c),
        }
    }
    quoted.push('"');
    quoted
}

/// The systemd unit. Without `system_user` it is the user unit (`systemctl --user`); with it, a
/// system unit that runs the same hub as that user, for a computer whose user manager cannot be
/// reached. The hardening the Debian unit adds needs privileges a user manager lacks, so the user
/// unit keeps to what works there; the private umask and the state checks protect the data. The
/// system unit has it ([`system_hardening`]).
pub fn systemd_unit(exe: &Path, layout: &Layout, system_user: Option<&str>) -> String {
    let exec = [
        systemd_quote(&exe.display().to_string()),
        "--config".to_owned(),
        systemd_quote(&layout.config.display().to_string()),
        "serve".to_owned(),
    ]
    .join(" ");
    let (user, after, hardening, wanted_by) = match system_user {
        Some(user) => (
            format!("User={user}\n"),
            "After=network-online.target\nWants=network-online.target\n",
            system_hardening(layout),
            "multi-user.target",
        ),
        None => (String::new(), "", String::new(), "default.target"),
    };
    format!(
        "# {header}\n\
         [Unit]\n\
         Description=trackex hub (LAN)\n\
         Documentation=https://magrathean.uk/solutions/trackex/\n\
         {after}\
         StartLimitIntervalSec=300\n\
         StartLimitBurst=5\n\
         \n\
         [Service]\n\
         Type=simple\n\
         {user}\
         ExecStart={exec}\n\
         Restart=on-failure\n\
         RestartSec=5\n\
         UMask=0077\n\
         NoNewPrivileges=true\n\
         {hardening}\
         \n\
         [Install]\n\
         WantedBy={wanted_by}\n",
        header = definition_header(exe, layout),
    )
}

/// The Debian unit's sandbox as far as it fits a hub in a home folder: no capabilities, a file system
/// that is read-only outside the hub's own directories, and home itself still readable, because the
/// program is there too.
fn system_hardening(layout: &Layout) -> String {
    let mut settings = "CapabilityBoundingSet=\n\
                        PrivateDevices=true\n\
                        PrivateTmp=true\n\
                        ProtectControlGroups=true\n\
                        ProtectKernelModules=true\n\
                        ProtectKernelTunables=true\n\
                        ProtectKernelLogs=true\n\
                        ProtectClock=true\n\
                        ProtectHostname=true\n\
                        RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6\n\
                        RestrictNamespaces=true\n\
                        RestrictRealtime=true\n\
                        RestrictSUIDSGID=true\n\
                        LockPersonality=true\n\
                        MemoryDenyWriteExecute=true\n\
                        SystemCallArchitectures=native\n"
        .to_owned();
    // The config can keep the database and the recovery roots elsewhere. The `-` lets the hub start,
    // and say so itself, when one of them is not there.
    let mut writable = vec![layout.data_dir.clone()];
    if let Ok(config) = Config::load(&layout.config) {
        writable.extend(config.database.parent().map(Path::to_path_buf));
        // SQLite writes beside the file a linked database leads to, and the copies made before an
        // upgrade can be kept elsewhere through a link too.
        if config.database.is_symlink()
            && let Ok(file) = config.database.canonicalize()
        {
            writable.extend(file.parent().map(Path::to_path_buf));
        }
        let copies = config.database.with_file_name("pre-upgrade");
        if copies.is_symlink() {
            writable.extend(copies.canonicalize());
        }
        if let Some(recovery) = config.recovery {
            writable.extend([recovery.authority, recovery.journal, recovery.deltas]);
        }
    }
    writable.dedup();
    let paths: Vec<String> = writable.iter().map(|p| p.display().to_string()).collect();
    // These two characters have no spelling in the list that every systemd reads alike. A wrong list
    // would keep the hub from starting, so such a path goes without the read-only file system.
    if !paths.iter().any(|p| p.contains(['"', '\\'])) {
        settings.push_str("ProtectSystem=strict\nReadWritePaths=");
        settings.push_str(
            &paths
                .iter()
                .map(|p| format!("\"-{}\"", p.replace('%', "%%")))
                .collect::<Vec<_>>()
                .join(" "),
        );
        settings.push('\n');
    }
    settings
}

/// The program an installed service definition runs: the first `<string>` of the plist's
/// `ProgramArguments`, or the first word of the unit's `ExecStart`.
pub fn service_program(definition: &str) -> Option<PathBuf> {
    if let Some(rest) = definition.split("<key>ProgramArguments</key>").nth(1) {
        let array = &rest[..rest.find("</array>")?];
        // The Mac app's keep-awake wraps the hub in `caffeinate -i`: the hub is the next word.
        return array
            .split("<string>")
            .skip(1)
            .filter_map(|item| item.split("</string>").next())
            .map(|text| {
                text.replace("&lt;", "<")
                    .replace("&gt;", ">")
                    .replace("&amp;", "&")
            })
            .find(|word| word != CAFFEINATE && !word.starts_with('-'))
            .map(PathBuf::from);
    }
    let line = definition
        .lines()
        .find_map(|l| l.strip_prefix("ExecStart="))?;
    let mut word = String::new();
    let mut chars = line.chars();
    if line.starts_with('"') {
        chars.next();
        while let Some(c) = chars.next() {
            match c {
                '\\' => word.push(chars.next()?),
                '"' => break,
                '%' | '$' => {
                    chars.next();
                    word.push(c);
                }
                c => word.push(c),
            }
        }
    } else {
        word = line.split_whitespace().next()?.to_owned();
    }
    Some(PathBuf::from(word))
}

/// The result of one external command.
#[derive(Debug, Clone, Default)]
pub struct Ran {
    pub success: bool,
    /// The exit status, when the program exited (not killed by a signal).
    pub code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
}

impl Ran {
    fn reason(&self) -> String {
        let text = if self.stderr.trim().is_empty() {
            self.stdout.trim()
        } else {
            self.stderr.trim()
        };
        if text.is_empty() {
            "it failed without a message".to_owned()
        } else {
            text.to_owned()
        }
    }
}

/// The external commands `setup` runs (`launchctl`, `systemctl`, `loginctl`), behind a trait so
/// the tests drive `setup` without touching the computer's services.
pub trait System {
    fn run(&mut self, program: &str, args: &[&str]) -> std::io::Result<Ran>;
    /// Whether systemd is the running init (`/run/systemd/system` exists).
    fn systemd_running(&self) -> bool;
    /// How long `uninstall` waits for launchd to finish stopping the hub after `bootout`.
    fn stop_timeout(&self) -> Duration {
        STOP_TIMEOUT
    }
    /// This computer's private LAN address ([`cli::detect_lan_address`]).
    fn lan_address(&self) -> Result<IpAddr, CliError> {
        cli::detect_lan_address()
    }
    /// Whether `ip` is an address of this computer ([`cli::is_local_address`]).
    fn is_local_address(&self, ip: IpAddr) -> bool {
        cli::is_local_address(ip)
    }
}

/// The real computer.
#[derive(Debug, Default)]
pub struct RealSystem;

impl System for RealSystem {
    fn run(&mut self, program: &str, args: &[&str]) -> std::io::Result<Ran> {
        let output = std::process::Command::new(program)
            .args(args)
            .stdin(std::process::Stdio::null())
            .output()?;
        Ok(Ran {
            success: output.status.success(),
            code: output.status.code(),
            stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        })
    }

    fn systemd_running(&self) -> bool {
        Path::new("/run/systemd/system").is_dir()
    }
}

fn run_ok(sys: &mut dyn System, program: &str, args: &[&str]) -> Result<Ran, CliError> {
    let ran = sys
        .run(program, args)
        .map_err(|e| CliError(format!("cannot run {program}: {e}")))?;
    if ran.success {
        Ok(ran)
    } else {
        Err(CliError(format!(
            "{program} {} failed: {}",
            args.join(" "),
            ran.reason()
        )))
    }
}

/// Options of `setup`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SetupOptions {
    pub port: Option<u16>,
    pub advertise_host: Option<String>,
}

/// What [`install`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Installed {
    /// The per-user service is installed and running; `changed` when its definition was
    /// (re)written, which restarts it.
    Service { changed: bool },
    /// The user's service manager cannot be reached: the system unit was written to `unit` and
    /// `command` is the one sudo command that installs and starts it.
    NeedsSudo { unit: PathBuf, command: String },
    /// A system unit installed earlier with that sudo command runs the hub, and it is current.
    SystemService,
    /// The installed system unit is older than this program and config (an upgrade, a rebuilt
    /// binary, an edited port), or the sudo command has not yet finished restarting the hub on it:
    /// the unit was written to `unit` and `command` is the one sudo command that installs it and
    /// restarts the hub.
    SystemServiceOutdated { unit: PathBuf, command: String },
}

/// The system unit's name for `user` (one per user, beside the Debian package's own unit).
pub fn system_unit_name(user: &str) -> String {
    format!("trackex-hub-{user}.service")
}

/// The directory system units are installed into.
pub const SYSTEM_UNIT_DIR: &str = "/etc/systemd/system";

/// Single-quotes `text` for a POSIX shell.
fn sh_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// The marker in the data directory for a service update whose restart has not succeeded yet.
const SERVICE_UPDATE_PENDING: &str = "service-update-pending";

/// The one sudo command that installs (or updates) the system unit written to `unit` and
/// (re)starts the hub: `restart` also replaces a running old process. Only after a successful
/// restart does it remove the `pending` marker, so an interrupted run is asked for again.
pub fn system_unit_command(unit: &Path, name: &str, unit_dir: &Path, pending: &Path) -> String {
    let quoted = |path: &Path| sh_quote(&path.display().to_string()).replace('\'', r"'\''");
    format!(
        "sudo sh -c 'install -m 0644 -o root -g root {} {}/ && systemctl daemon-reload && \
         systemctl enable {name} && systemctl restart {name} && rm -f {}'",
        quoted(unit),
        quoted(unit_dir),
        quoted(pending),
    )
}

/// Writes the config when missing, then installs and starts the service. Never touches an existing
/// config, database or certificate.
pub fn install(
    host: &Host,
    layout: &Layout,
    exe: &Path,
    options: &SetupOptions,
    sys: &mut dyn System,
) -> Result<Installed, CliError> {
    if host.uid == 0 {
        return Err(CliError(
            "setup does not install the hub for root: the hub accepts connections from the network \
             and needs none of root's rights. Run setup as an ordinary user, without sudo, or use the \
             Debian package, which runs the hub as a user of its own. A hub that setup installed for \
             root earlier keeps running; trackex-hub setup --uninstall removes its service and keeps \
             the data"
                .to_owned(),
        ));
    }
    if host.os == Os::Linux && !sys.systemd_running() {
        return Err(CliError(format!(
            "systemd is not running on this computer, so setup cannot install a service. On \
             WSL2 add the two lines [boot] and systemd=true to /etc/wsl.conf, run wsl --shutdown \
             in Windows and open the Linux terminal again; elsewhere run the hub in a terminal \
             you keep open: trackex-hub --config {} serve",
            sh_quote(&layout.config.display().to_string())
        )));
    }
    refuse_other_install(layout, exe)?;
    write_config_if_missing(layout, options, sys)?;
    make_config_private(layout)?;
    check_config_and_state(layout, sys)?;
    // Keep concurrent setup runs from clearing each other's pending update.
    let _setup_lock = cli::lock_file(&layout.config)?;
    refuse_other_install(layout, exe)?;
    match host.os {
        Os::MacOs => install_launch_agent(host, layout, exe, sys),
        Os::Linux => install_systemd(host, layout, exe, sys),
    }
}

/// Refuses a service definition that runs another copy of the hub which still exists (the Mac
/// app, or a second install): two installers fighting over one service helps nobody. A definition
/// whose program is gone (a moved or removed install) is replaced.
fn refuse_other_install(layout: &Layout, exe: &Path) -> Result<(), CliError> {
    let Some((program, by_app)) = other_owner(layout, exe) else {
        return Ok(());
    };
    let remove = if by_app {
        "the Trackex Hub app runs it: use the app, or choose Remove Hub Service in the app first"
    } else {
        "remove that service first with trackex-hub setup --uninstall"
    };
    Err(CliError(format!(
        "the hub service {} runs another copy of the hub ({}); {remove}, then run setup again",
        layout.service_file.display(),
        program.display()
    )))
}

/// The other copy of the hub that owns the installed service definition, while that program
/// exists, and whether it is the Mac app; `None` when the definition is this program's, its
/// program is gone, or there is no definition.
fn other_owner(layout: &Layout, exe: &Path) -> Option<(PathBuf, bool)> {
    let existing = std::fs::read_to_string(&layout.service_file).ok()?;
    let program = service_program(&existing)?;
    if same_file(&program, exe) || !program.exists() {
        return None;
    }
    let by_app = program
        .to_str()
        .is_some_and(|p| p.ends_with(".app/Contents/MacOS/trackex-hub"));
    Some((program, by_app))
}

fn same_file(a: &Path, b: &Path) -> bool {
    a == b || matches!((a.canonicalize(), b.canonicalize()), (Ok(a), Ok(b)) if a == b)
}

/// The address `setup` has the hub listen on for the advertised `host`; never a wildcard. A
/// loopback address (or `localhost`) when that is what is advertised; the advertised address
/// itself when it is a private address of this computer; otherwise (a host name, or an address
/// the computer does not hold) the detected private address of this computer. Without one it
/// refuses and says what to pass.
pub fn setup_bind(host: &str, port: u16, sys: &dyn System) -> Result<SocketAddr, CliError> {
    // Config loading drops the final dot of a fully qualified name, so `localhost.` is `localhost`.
    let name = host.strip_suffix('.').unwrap_or(host);
    let ip = if name.eq_ignore_ascii_case("localhost") {
        Some(IpAddr::V4(Ipv4Addr::LOCALHOST))
    } else {
        host.parse::<IpAddr>().ok().map(|ip| ip.to_canonical())
    };
    match ip {
        Some(ip) if ip.is_loopback() => return Ok(SocketAddr::new(ip, port)),
        Some(ip) if config::is_allowed_bind(ip) && sys.is_local_address(ip) => {
            return Ok(SocketAddr::new(ip, port));
        }
        _ => {}
    }
    let none = || {
        CliError(format!(
            "setup listens only on a private address of this computer and found none to serve \
             {host} from; pass this computer's private IP address with --advertise-host (for \
             example --advertise-host 192.168.1.20; ipconfig getifaddr en0 on macOS or \
             hostname -I on Linux shows it), or --advertise-host 127.0.0.1 to serve this \
             computer only"
        ))
    };
    match sys.lan_address() {
        Ok(ip)
            if !ip.is_unspecified()
                && !ip.is_loopback()
                && config::is_allowed_bind(ip)
                && sys.is_local_address(ip) =>
        {
            Ok(SocketAddr::new(ip, port))
        }
        _ => Err(none()),
    }
}

/// Runs `init` for the LAN shape when no config exists: the detected private address (or
/// `--advertise-host`) is advertised, and the hub listens on one address of this computer
/// ([`setup_bind`]), never on all interfaces.
fn write_config_if_missing(
    layout: &Layout,
    options: &SetupOptions,
    sys: &dyn System,
) -> Result<(), CliError> {
    if layout.config.exists() {
        if options.port.is_some() || options.advertise_host.is_some() {
            eprintln!(
                "trackex-hub: {} exists, so --port and --advertise-host are ignored (edit the file \
                 to change them)",
                layout.config.display()
            );
        }
        return Ok(());
    }
    let host = match &options.advertise_host {
        Some(host) => host.clone(),
        None => sys.lan_address()?.to_string(),
    };
    let port = options.port.unwrap_or(cli::DEFAULT_PORT);
    let bind = setup_bind(&host, port, sys)?;
    cli::init(&layout.config, bind, &host, &layout.database)
}

/// The per-user config is private to the user (0600) whatever the umask it was written under.
/// (`init` itself keeps the umask: the Debian package's service user reads a root-written one.)
fn make_config_private(layout: &Layout) -> Result<(), CliError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&layout.config, std::fs::Permissions::from_mode(0o600)).map_err(
            |e| {
                CliError(format!(
                    "cannot make {} private: {e}",
                    layout.config.display()
                ))
            },
        )?;
    }
    #[cfg(not(unix))]
    let _ = layout;
    Ok(())
}

/// The checks `serve` makes before it opens anything, made here so a config or state directory the
/// hub would refuse fails `setup` at once with the fix, instead of installing a service that
/// restarts in a loop and a 90 s wait for a hub that never becomes ready.
fn check_config_and_state(layout: &Layout, sys: &dyn System) -> Result<(), CliError> {
    let config = Config::load(&layout.config)
        .map_err(|e| CliError(format!("{}: {e}", layout.config.display())))?;
    let bind = config.bind.ip();
    if !bind.is_unspecified() && !sys.is_local_address(bind) {
        let present = sys
            .lan_address()
            .map_or_else(|_| "not known".to_owned(), |ip| ip.to_string());
        return Err(CliError(format!(
            "the config has the hub listen on {bind}, which is not an address of this computer now \
             (its present address is {present}), so setup changed nothing. In {} set `bind` to the \
             present address with port {}, and `advertise_host` too if it is an address, then run \
             setup again; phones that paired with the old address must pair again. A fixed address \
             (a DHCP reservation in the router) stops this from happening again",
            layout.config.display(),
            config.bind.port()
        )));
    }
    cli::check_private_state(&config.database)
        .map_err(|e| CliError(format!("setup did not install the service: {}", e.0)))
}

/// Writes `text` to `path` when it differs; true when it was written. The file is private to the
/// user (0600) and a missing parent is created 0700, whatever the umask; an existing file with the
/// same text is made 0600 too.
pub(crate) fn write_if_changed(path: &Path, text: &str) -> Result<bool, CliError> {
    let failed = |e: std::io::Error| CliError(format!("cannot write {}: {e}", path.display()));
    #[cfg(unix)]
    let private = |p: &Path| {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o600))
    };
    #[cfg(not(unix))]
    let private = |_: &Path| Ok::<(), std::io::Error>(());
    if std::fs::read_to_string(path).is_ok_and(|old| old == text) {
        private(path).map_err(failed)?;
        return Ok(false);
    }
    if let Some(dir) = path.parent() {
        cli::create_private_dir(dir)?;
    }
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".new");
    let tmp = PathBuf::from(tmp);
    remove_file(&tmp)?;
    let mut create = std::fs::OpenOptions::new();
    create.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut create, 0o600);
    let mut file = create.open(&tmp).map_err(failed)?;
    private(&tmp).map_err(failed)?;
    file.write_all(text.as_bytes()).map_err(failed)?;
    file.sync_all().map_err(failed)?;
    drop(file);
    std::fs::rename(&tmp, path).map_err(failed)?;
    Ok(true)
}

fn write_service_update(layout: &Layout, definition: &str) -> Result<(PathBuf, bool), CliError> {
    let pending = layout.data_dir.join(SERVICE_UPDATE_PENDING);
    if !std::fs::read_to_string(&layout.service_file).is_ok_and(|old| old == definition) {
        write_if_changed(&pending, "")?;
    }
    let changed = write_if_changed(&layout.service_file, definition)?;
    let still_pending = changed || pending.try_exists()?;
    Ok((pending, still_pending))
}

fn install_launch_agent(
    host: &Host,
    layout: &Layout,
    exe: &Path,
    sys: &mut dyn System,
) -> Result<Installed, CliError> {
    if let Some(logs) = &layout.log_dir {
        cli::create_private_dir(logs)?;
    }
    let (pending, changed) = write_service_update(layout, &launch_agent_plist(exe, layout))?;
    let domain = format!("gui/{}", host.uid);
    let target = format!("{domain}/{LAUNCHD_LABEL}");
    let loaded = sys
        .run("/bin/launchctl", &["print", &target])
        .is_ok_and(|r| r.success);
    if loaded && changed {
        run_ok(sys, "/bin/launchctl", &["bootout", &target])?;
    }
    // Clears a disabled override (the Mac app's Stop), so the hub also starts at the next login.
    run_ok(sys, "/bin/launchctl", &["enable", &target])?;
    let plist = layout.service_file.display().to_string();
    if loaded && !changed {
        run_ok(sys, "/bin/launchctl", &["kickstart", &target])?;
    } else {
        bootstrap(sys, &domain, &plist)?;
    }
    remove_file(&pending)?;
    Ok(Installed::Service { changed })
}

/// `launchctl bootstrap`, retried for a few seconds: right after a `bootout` launchd can still
/// report the label as present while it finishes stopping the old process.
fn bootstrap(sys: &mut dyn System, domain: &str, plist: &str) -> Result<(), CliError> {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        match run_ok(sys, "/bin/launchctl", &["bootstrap", domain, plist]) {
            Ok(_) => return Ok(()),
            Err(e) if Instant::now() >= deadline => return Err(e),
            Err(_) => std::thread::sleep(Duration::from_millis(500)),
        }
    }
}

/// Where a session without `XDG_CONFIG_HOME` puts the user unit.
fn default_user_unit(host: &Host) -> PathBuf {
    host.home.join(".config/systemd/user").join(SYSTEMD_UNIT)
}

/// An installed per-user unit, looked for where this session says it lives and at the default.
fn existing_user_unit(host: &Host, layout: &Layout) -> Option<PathBuf> {
    [layout.service_file.clone(), default_user_unit(host)]
        .into_iter()
        .find(|unit| unit.symlink_metadata().is_ok())
}

fn install_systemd(
    host: &Host,
    layout: &Layout,
    exe: &Path,
    sys: &mut dyn System,
) -> Result<Installed, CliError> {
    let system_name = system_unit_name(&host.user);
    let installed_system_unit = layout.system_unit_dir.join(&system_name);
    let unit = layout.data_dir.join(&system_name);
    // Built only where it is used: each one fingerprints the binary and the config.
    let system_definition = || systemd_unit(exe, layout, Some(&host.user));
    let system_pending = layout.data_dir.join(SERVICE_UPDATE_PENDING);
    let prepare_system_unit = |definition: &str| -> Result<String, CliError> {
        write_if_changed(&unit, definition)?;
        write_if_changed(&system_pending, "")?;
        Ok(system_unit_command(
            &unit,
            &system_name,
            &layout.system_unit_dir,
            &system_pending,
        ))
    };
    // A system unit from the sudo fallback owns the hub whether or not the user manager is
    // reachable now: a user unit beside it would fight it for the port.
    if installed_system_unit.exists() {
        let definition = system_definition();
        if std::fs::read_to_string(&installed_system_unit)
            .is_ok_and(|installed| installed == definition)
            && !system_pending.try_exists()?
        {
            return Ok(Installed::SystemService);
        }
        let command = prepare_system_unit(&definition)?;
        return Ok(Installed::SystemServiceOutdated { unit, command });
    }
    let user_manager = sys
        .run("systemctl", &["--user", "show-environment"])
        .is_ok_and(|r| r.success);
    if !user_manager {
        // A user service installed earlier (here or from a session with another XDG_CONFIG_HOME)
        // still wins: a second, system-wide one would fight it for the port at every boot.
        if let Some(existing) = existing_user_unit(host, layout) {
            return Err(CliError(format!(
                "{} already runs the hub as a user service, but this session cannot reach your \
                 systemd user manager, so no second service was set up; run trackex-hub setup \
                 from your own login session (not through sudo or su, and with the same \
                 XDG_CONFIG_HOME as the first install)",
                existing.display()
            )));
        }
        let command = prepare_system_unit(&system_definition())?;
        return Ok(Installed::NeedsSudo { unit, command });
    }
    let (pending, changed) = write_service_update(layout, &systemd_unit(exe, layout, None))?;
    run_ok(sys, "systemctl", &["--user", "daemon-reload"])?;
    run_ok(sys, "systemctl", &["--user", "enable", SYSTEMD_UNIT])?;
    // A hub that crash-looped earlier (a port in use, a state mode the hub refused) has hit the
    // unit's start limit; until it is reset systemd refuses a start for the rest of the window.
    let _ = sys.run("systemctl", &["--user", "reset-failed", SYSTEMD_UNIT]);
    let action = if changed { "restart" } else { "start" };
    run_ok(sys, "systemctl", &["--user", action, SYSTEMD_UNIT])?;
    remove_file(&pending)?;
    ensure_linger(host, layout, sys);
    Ok(Installed::Service { changed })
}

/// The file in the data directory that records that `setup` turned lingering on, so
/// `setup --uninstall` turns it back off (and leaves a user's own lingering alone).
pub const LINGER_MARKER: &str = "setup-enabled-linger";

/// A user service stops when its user logs out unless lingering is on. `loginctl enable-linger`
/// for oneself is allowed without sudo on most distributions; when it is not, the one sudo
/// command is printed and the hub still runs while the user is logged in.
/// Only a confirmed `Linger=no` before a successful enable makes lingering `setup`'s to turn off:
/// after a failed or unclear query it may have been on already, for the user's other services.
fn ensure_linger(host: &Host, layout: &Layout, sys: &mut dyn System) {
    let state = sys
        .run("loginctl", &["show-user", &host.user, "--property=Linger"])
        .ok()
        .filter(|r| r.success);
    let state = state.as_ref().map(|r| r.stdout.trim());
    if state == Some("Linger=yes") {
        return;
    }
    let was_off = state == Some("Linger=no");
    let enabled = sys
        .run("loginctl", &["enable-linger", &host.user])
        .is_ok_and(|r| r.success);
    if enabled && !was_off {
        eprintln!(
            "trackex-hub: lingering is on; setup could not tell whether it was on before, so \
             setup --uninstall leaves it on"
        );
    } else if enabled {
        if let Err(e) = std::fs::write(layout.data_dir.join(LINGER_MARKER), "") {
            eprintln!(
                "trackex-hub: lingering is on; setup --uninstall cannot turn it off again ({e})"
            );
        }
    } else {
        eprintln!(
            "trackex-hub: the hub stops when you log out; to keep it running, run once: \
             sudo loginctl enable-linger {}",
            sh_quote(&host.user)
        );
    }
}

/// What [`uninstall`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Uninstalled {
    /// Whether a service definition was removed.
    pub removed_service: bool,
    /// The sudo command that removes a system unit `setup` cannot remove itself.
    pub system_unit_command: Option<String>,
    /// Whether the data directory (and the macOS logs) were deleted.
    pub deleted_data: bool,
}

/// How long `uninstall` waits for launchd to finish stopping the hub after `bootout`.
pub const STOP_TIMEOUT: Duration = Duration::from_secs(45);

/// What a service manager says about the hub. A probe that fails (the program cannot run, a
/// session without a manager, an answer it does not document) is `Unknown`, never stopped.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Probe {
    Running,
    Stopped,
    Unknown(String),
}

/// launchctl's exit status for a service it does not know (`print` of an unloaded job).
const LAUNCHCTL_NO_SUCH_SERVICE: i32 = 113;

/// Whether launchd has the LaunchAgent loaded.
fn launchd_probe(sys: &mut dyn System, target: &str) -> Probe {
    match sys.run("/bin/launchctl", &["print", target]) {
        Ok(r) if r.success => Probe::Running,
        Ok(r) if r.code == Some(LAUNCHCTL_NO_SUCH_SERVICE) => Probe::Stopped,
        Ok(r) => Probe::Unknown(format!("launchctl print {target}: {}", r.reason())),
        Err(e) => Probe::Unknown(format!("cannot run launchctl: {e}")),
    }
}

/// Whether the systemd user unit runs: `is-active` prints `inactive` or `failed` for a stopped
/// unit; anything else (active, activating, deactivating, or nothing because the manager could
/// not be reached) is not a stop.
fn systemd_probe(sys: &mut dyn System) -> Probe {
    match sys.run("systemctl", &["--user", "is-active", SYSTEMD_UNIT]) {
        Ok(r) => match r.stdout.trim() {
            "inactive" | "failed" => Probe::Stopped,
            "" => Probe::Unknown(format!(
                "systemctl --user is-active {SYSTEMD_UNIT}: {}",
                r.reason()
            )),
            _ => Probe::Running,
        },
        Err(e) => Probe::Unknown(format!("cannot run systemctl: {e}")),
    }
}

/// The error for `--delete-data` when the hub may still be running: deleting its database and
/// certificate under a live hub would leave it serving from deleted files.
fn refuse_delete(why: &str) -> CliError {
    CliError(format!(
        "{why}, so the data was not deleted; stop the hub and run setup --uninstall --delete-data \
         again"
    ))
}

/// The databases whose lock `--delete-data` takes, each file once: the per-user one, the one the
/// config names when it points elsewhere, and every other one beside the per-user one that has a
/// lock, since a running hub keeps the database it started with when the config changes later. The
/// key is read without [`Config::load`]: a hub started before the config stopped loading still
/// holds the database it names.
fn databases(layout: &Layout) -> Result<Vec<PathBuf>, CliError> {
    let mut found = vec![layout.database.clone()];
    found.extend(
        std::fs::read_to_string(&layout.config)
            .ok()
            .and_then(|text| text.parse::<toml::Table>().ok())
            .and_then(|table| table.get("database")?.as_str().map(PathBuf::from)),
    );
    let unread = |e: std::io::Error| {
        refuse_delete(&format!(
            "cannot list the databases in {} ({e})",
            layout.data_dir.display()
        ))
    };
    match std::fs::read_dir(&layout.data_dir) {
        Ok(entries) => {
            for entry in entries {
                let path = entry.map_err(unread)?.path();
                let locked = path.with_extension("");
                // Setup's own lock on the config is no database's.
                if path.extension().is_some_and(|e| e == "lock")
                    && locked != layout.config
                    && locked.is_file()
                {
                    found.push(locked);
                }
            }
        }
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(e) => return Err(unread(e)),
    }
    let mut seen = Vec::new();
    found.retain(|path| {
        let file = cli::resolved_database(path).unwrap_or_else(|_| path.clone());
        let new = !seen.contains(&file);
        seen.push(file);
        new
    });
    Ok(found)
}

/// Who holds `sidecar` open, best effort (`lsof`, then `ps` for the command lines).
fn lock_holders(sys: &mut dyn System, sidecar: &Path) -> Option<String> {
    let path = sidecar.display().to_string();
    let pids = sys.run("lsof", &["-t", "--", &path]).ok()?;
    let pids = pids
        .stdout
        .split_whitespace()
        .filter(|p| p.chars().all(|c| c.is_ascii_digit()))
        .collect::<Vec<_>>()
        .join(",");
    if pids.is_empty() {
        return None;
    }
    let ps = sys.run("ps", &["-o", "pid=,command=", "-p", &pids]).ok()?;
    let text = ps
        .stdout
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join("; ");
    Some(if text.is_empty() {
        format!("process {pids}")
    } else {
        text
    })
}

/// Takes the hub's own lock on every database the data directory holds, the proof that no hub
/// uses it; the locks are kept until the caller drops them, after the delete. A held lock refuses
/// and names the holder.
///
/// A database inside a directory being removed takes the outer lock too (kept beside that
/// directory, so it survives the removal and no start or migration can take a replacement lock
/// meanwhile); one whose outer lock would lie inside the tree is refused.
fn lock_data(
    layout: &Layout,
    sys: &mut dyn System,
    targets: &[Target],
) -> Result<Vec<cli::DatabaseLock>, CliError> {
    let mut locks = Vec::new();
    for database in databases(layout)? {
        let Some(parent) = database.parent().filter(|p| p.is_dir()) else {
            continue;
        };
        let doomed = parent
            .canonicalize()
            .is_ok_and(|parent| targets.iter().any(|t| parent.starts_with(&t.path)));
        let attempt = if doomed {
            if let Some(outer) = cli::outer_lock_for(&database)
                .map_err(|e| refuse_delete(&format!("cannot resolve the lock ({})", e.0)))?
                && targets.iter().any(|t| outer.starts_with(&t.path))
            {
                return Err(refuse_delete(&format!(
                    "the lock for {} would lie inside the data being deleted",
                    database.display()
                )));
            }
            cli::try_lock_database_for_removal(&database)
        } else {
            cli::try_lock_database(&database)
        };
        match attempt
            .map_err(|e| refuse_delete(&format!("cannot take the hub's lock ({})", e.0)))?
        {
            LockAttempt::Locked(lock) => locks.push(lock),
            LockAttempt::Busy(sidecar) => {
                let who = lock_holders(sys, &sidecar).unwrap_or_else(|| {
                    "a hub this user's service does not run: one started in a terminal with \
                     serve, or one another service manager runs (a system unit, a container)"
                        .to_owned()
                });
                return Err(refuse_delete(&format!(
                    "{} is in use by a running hub ({who})",
                    database.display()
                )));
            }
        }
    }
    Ok(locks)
}

/// Stops and removes the per-user service, then (with `delete_data`) deletes the data while
/// holding the hub's own database lock. It refuses, removing nothing more, when the service
/// belongs to another copy of the hub, when a user unit is also (or only) at the default location
/// while this session's `XDG_CONFIG_HOME` points elsewhere, when it cannot confirm the hub stopped,
/// or when a hub
/// still holds the data. With `delete_data` it first refuses, before touching the service, a config
/// that keeps data elsewhere (see [`refuse_data_elsewhere`]) and a
/// directory that is not the hub's own, that sits behind a redirect below home, or that is not
/// at least two levels below home (see [`removal_targets`]).
pub fn uninstall(
    host: &Host,
    layout: &Layout,
    exe: &Path,
    delete_data: bool,
    sys: &mut dyn System,
) -> Result<Uninstalled, CliError> {
    if host.os == Os::Linux {
        refuse_default_user_unit(host, layout)?;
    }
    if let Some((program, by_app)) = other_owner(layout, exe) {
        let how = if by_app {
            "the Trackex Hub app runs it: choose Remove Hub Service (or Delete Hub and Data) in the app"
                .to_owned()
        } else {
            format!(
                "remove it with that copy: '{}' setup --uninstall",
                program.display()
            )
        };
        return Err(CliError(format!(
            "the hub service {} runs another copy of the hub ({}), so nothing was removed; {how}",
            layout.service_file.display(),
            program.display()
        )));
    }
    // Every removal target is checked, after symlinks, before the service or any data changes.
    let targets = if delete_data {
        let targets = removal_targets(layout, &host.home)?;
        refuse_data_elsewhere(layout, &targets)?;
        targets
    } else {
        Vec::new()
    };
    let had_service = layout.service_file.exists();
    match host.os {
        Os::MacOs => uninstall_launch_agent(host, layout, had_service || delete_data, sys)?,
        Os::Linux if had_service => uninstall_systemd(host, layout, sys)?,
        Os::Linux => {}
    }
    let name = system_unit_name(&host.user);
    let system_unit = layout.system_unit_dir.join(&name);
    let system_unit_command = (host.os == Os::Linux && system_unit.exists()).then(|| {
        format!(
            "sudo sh -c 'systemctl disable --now {name} && rm {} && systemctl daemon-reload'",
            sh_quote(&system_unit.display().to_string()).replace('\'', r"'\''")
        )
    });
    if delete_data {
        if system_unit_command.is_some() {
            return Err(CliError(
                "the hub still runs as a system service. Run trackex-hub setup --uninstall \
                 to see the removal command."
                    .to_owned(),
            ));
        }
        let locks = lock_data(layout, sys, &targets)?;
        // Checked again under the locks: what is removed is what was checked and locked.
        if removal_targets(layout, &host.home)? != targets {
            return Err(refuse_delete(
                "the data directories changed during the check",
            ));
        }
        for target in &targets {
            delete_dir(&target.path)?;
        }
        drop(locks);
    }
    Ok(Uninstalled {
        removed_service: had_service,
        system_unit_command,
        deleted_data: delete_data,
    })
}

/// Refuses to uninstall while a user unit sits at the default location and this session's
/// `XDG_CONFIG_HOME` points elsewhere: which unit the user manager runs is then not known, and
/// reporting no service would leave that one enabled.
fn refuse_default_user_unit(host: &Host, layout: &Layout) -> Result<(), CliError> {
    let default = default_user_unit(host);
    if let (Some(a), Some(b)) = (default.parent(), layout.service_file.parent())
        && same_file(a, b)
    {
        return Ok(());
    }
    match default.symlink_metadata() {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(CliError(format!(
            "cannot inspect {} ({e}), so nothing was removed",
            default.display()
        ))),
        Ok(_) => Err(CliError(format!(
            "a hub service is installed at {}, but XDG_CONFIG_HOME points this session elsewhere, \
             so nothing was removed; run env -u XDG_CONFIG_HOME trackex-hub setup --uninstall \
             (add --delete-data if you meant to delete the data)",
            default.display()
        ))),
    }
}

/// Refuses `--delete-data` when it would leave history behind while the config that names it goes: a
/// database outside `targets`, or one named by a relative path (an older hub accepted those), which
/// could be a live database in `targets` that [`lock_data`] does not lock. A recovery-managed
/// history is never deleted this way, wherever its roots are, as `remove-data` refuses it too. The
/// keys are read without [`Config::load`], which refuses an old but genuine config.
fn refuse_data_elsewhere(layout: &Layout, targets: &[Target]) -> Result<(), CliError> {
    let text = match std::fs::read_to_string(&layout.config) {
        Ok(text) => text,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => {
            return Err(refuse_delete(&format!(
                "cannot read {} to see where the hub keeps its data ({e})",
                layout.config.display()
            )));
        }
    };
    // A config that is no TOML names nothing that can be checked or locked, and a hub started
    // before it broke may still run.
    let table = text.parse::<toml::Table>().map_err(|e| {
        refuse_delete(&format!(
            "cannot tell where the hub keeps its data until {} is corrected ({})",
            layout.config.display(),
            e.message()
        ))
    })?;
    let mut reasons = Vec::new();
    let mut left = Vec::new();
    // Without the key the hub uses the default database, which only counts when it is there.
    let database = table.get("database").and_then(|value| value.as_str());
    let default = Path::new(config::DEFAULT_DATABASE);
    if let Some(database) = database
        .map(Path::new)
        .or_else(|| (table.contains_key("bind") && default.exists()).then_some(default))
    {
        if database.is_relative() {
            // An older hub resolved it in its own working directory, which is not known here, so
            // no lock taken here would prove that hub stopped.
            reasons.push(format!(
                "the database {:?} is a relative path, so it cannot tell which file a running hub \
                 uses",
                database.display().to_string()
            ));
        } else {
            let resolved =
                cli::resolved_database(database).unwrap_or_else(|_| database.to_path_buf());
            if !targets.iter().any(|t| resolved.starts_with(&t.path)) {
                let path = resolved.display().to_string();
                reasons.push(format!("the database {path} is outside what it deletes"));
                left.push(path);
            }
        }
    }
    if cli::config_mentions_recovery(&text) {
        let roots = table.get("recovery").and_then(|value| value.as_table());
        let named = roots
            .into_iter()
            .flat_map(|roots| roots.values())
            .filter_map(|root| root.as_str().map(str::to_owned));
        reasons.push("it never deletes a recovery-managed history".to_owned());
        left.extend(named);
    }
    if reasons.is_empty() {
        return Ok(());
    }
    left.push(layout.data_dir.display().to_string());
    Err(CliError(format!(
        "--delete-data does not work with {}: {}. Nothing was stopped or deleted. Run trackex-hub \
         setup --uninstall, which keeps the data, then delete it yourself: {}",
        layout.config.display(),
        reasons.join(", and "),
        left.join(", ")
    )))
}

/// Boots the LaunchAgent out and waits until launchd no longer has it; a probe launchd does not
/// answer clearly refuses (when there is something to remove) instead of guessing.
fn uninstall_launch_agent(
    host: &Host,
    layout: &Layout,
    must_know: bool,
    sys: &mut dyn System,
) -> Result<(), CliError> {
    let target = format!("gui/{}/{LAUNCHD_LABEL}", host.uid);
    match launchd_probe(sys, &target) {
        Probe::Stopped => {}
        Probe::Unknown(why) if must_know => {
            return Err(CliError(format!(
                "cannot tell whether launchd still runs the hub ({why}), so nothing was removed"
            )));
        }
        Probe::Unknown(_) => return Ok(()),
        Probe::Running => {
            run_ok(sys, "/bin/launchctl", &["bootout", &target])?;
            let timeout = sys.stop_timeout();
            let deadline = Instant::now() + timeout;
            loop {
                let probe = launchd_probe(sys, &target);
                if probe == Probe::Stopped {
                    break;
                }
                if Instant::now() >= deadline {
                    let why = match probe {
                        Probe::Unknown(why) => format!(" ({why})"),
                        _ => String::new(),
                    };
                    return Err(CliError(format!(
                        "the hub {target} was not confirmed stopped within {} s{why}, so nothing \
                         was removed",
                        timeout.as_secs()
                    )));
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        }
    }
    remove_file(&layout.service_file)?;
    // Clears a disabled override left by a stop, so a later install starts normally.
    let _ = sys.run("/bin/launchctl", &["enable", &target]);
    Ok(())
}

/// Stops and disables the user unit, confirms it stopped, then removes it; without a reachable
/// user manager, or with a stop it cannot confirm, the unit file stays and nothing is removed.
fn uninstall_systemd(host: &Host, layout: &Layout, sys: &mut dyn System) -> Result<(), CliError> {
    let user_manager = sys
        .run("systemctl", &["--user", "show-environment"])
        .is_ok_and(|r| r.success);
    if !user_manager {
        return Err(CliError(format!(
            "this session cannot reach your systemd user manager to stop the hub, so {} was left \
             in place and nothing was removed; run setup --uninstall from your own login session, \
             not through sudo or su",
            layout.service_file.display()
        )));
    }
    run_ok(
        sys,
        "systemctl",
        &["--user", "disable", "--now", SYSTEMD_UNIT],
    )
    .map_err(|e| CliError(format!("{}; nothing was removed", e.0)))?;
    match systemd_probe(sys) {
        Probe::Stopped => {}
        Probe::Running => {
            return Err(CliError(format!(
                "systemctl --user disable --now {SYSTEMD_UNIT} did not stop the hub, so nothing \
                 was removed (systemctl --user status {SYSTEMD_UNIT} shows why)"
            )));
        }
        Probe::Unknown(why) => {
            return Err(CliError(format!(
                "cannot tell whether the hub stopped ({why}), so nothing was removed"
            )));
        }
    }
    remove_file(&layout.service_file)?;
    run_ok(sys, "systemctl", &["--user", "daemon-reload"])?;
    let marker = layout.data_dir.join(LINGER_MARKER);
    if marker.exists() {
        match sys.run("loginctl", &["disable-linger", &host.user]) {
            Ok(r) if r.success => remove_file(&marker)?,
            _ => eprintln!(
                "trackex-hub: setup turned lingering on and could not turn it off; run: \
                 loginctl disable-linger {}",
                sh_quote(&host.user)
            ),
        }
    }
    Ok(())
}

fn remove_file(path: &Path) -> Result<(), CliError> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(CliError(format!("cannot remove {}: {e}", path.display()))),
    }
}

/// A directory `--delete-data` has checked: its resolved path and the identity of the directory
/// itself, compared again under the locks so what is deleted is what was checked.
#[derive(Debug, PartialEq, Eq)]
struct Target {
    path: PathBuf,
    identity: (u64, u64),
}

/// The directories `--delete-data` removes that exist. Each must be this hub's own: the data
/// directory holds the hub's config or its database, the log directory only `.log` files. No
/// component of its path below the resolved home may be a redirect (symbolic link), and it must
/// be at least two levels below home. Otherwise it is refused, naming the reason: redirect,
/// depth, or not a hub directory.
fn removal_targets(layout: &Layout, home: &Path) -> Result<Vec<Target>, CliError> {
    let mut targets: Vec<Target> = Vec::new();
    if let Some(target) = removal_target(&layout.data_dir, home, Kind::Data(layout))? {
        targets.push(target);
    }
    if let Some(logs) = &layout.log_dir
        && let Some(target) = removal_target(logs, home, Kind::Logs)?
        && !targets.contains(&target)
    {
        targets.push(target);
    }
    // One target inside another would be removed twice; the outer one is enough.
    let paths: Vec<PathBuf> = targets.iter().map(|t| t.path.clone()).collect();
    targets.retain(|t| !paths.iter().any(|o| *o != t.path && t.path.starts_with(o)));
    Ok(targets)
}

#[derive(Clone, Copy)]
enum Kind<'a> {
    Data(&'a Layout),
    Logs,
}

fn removal_target(dir: &Path, home: &Path, kind: Kind<'_>) -> Result<Option<Target>, CliError> {
    let refuse = |why: &str| CliError(format!("refusing to delete {}: {why}", dir.display()));
    let Ok(rest) = dir.strip_prefix(home) else {
        return Err(refuse("it is outside the home folder"));
    };
    if !dir.is_absolute()
        || rest
            .components()
            .any(|c| !matches!(c, Component::Normal(_)))
    {
        return Err(refuse("its path is not absolute and plain"));
    }
    if rest.components().count() < 2 {
        return Err(refuse(
            "it is the home folder or directly inside it; a hub directory is at least two \
             levels below home",
        ));
    }
    // Home is resolved once; every component below it is then looked at without following it.
    let mut path = home
        .canonicalize()
        .map_err(|e| refuse(&format!("cannot resolve the home folder ({e})")))?;
    let mut meta = None;
    for component in rest.components() {
        path.push(component);
        match std::fs::symlink_metadata(&path) {
            Ok(m) if m.file_type().is_symlink() => {
                return Err(refuse(&format!(
                    "{} is a redirect (symbolic link), so what it leads to is not known to be \
                     the hub's",
                    path.display()
                )));
            }
            Ok(m) if !m.is_dir() => {
                return Err(refuse(&format!("{} is not a directory", path.display())));
            }
            Ok(m) => meta = Some(m),
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(e) => {
                return Err(refuse(&format!("cannot inspect {} ({e})", path.display())));
            }
        }
    }
    let Some(meta) = meta else { return Ok(None) };
    if !is_hub_directory(&path, kind) {
        return Err(refuse(match kind {
            Kind::Data(_) => {
                "it is not a hub directory: it holds neither the hub's config nor its database"
            }
            Kind::Logs => "it is not a hub directory: it holds something other than .log files",
        }));
    }
    Ok(Some(Target {
        path,
        identity: identity(&meta),
    }))
}

#[cfg(unix)]
fn identity(meta: &std::fs::Metadata) -> (u64, u64) {
    use std::os::unix::fs::MetadataExt;
    (meta.dev(), meta.ino())
}

#[cfg(not(unix))]
fn identity(_: &std::fs::Metadata) -> (u64, u64) {
    (0, 0)
}

/// A TOML table that sets one of the hub's own keys (a stricter `Config::load` would refuse an old
/// but genuine config, and uninstall must still recognise it).
fn looks_like_hub_config(path: &Path) -> bool {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|text| text.parse::<toml::Table>().ok())
        .is_some_and(|t| {
            ["bind", "advertise_host", "database"]
                .iter()
                .any(|k| t.contains_key(*k))
        })
}

/// Whether `dir` is what the hub itself made: a data directory holds the hub's config (a TOML
/// table with the hub's keys) or its database as a plain file; a log directory holds only plain
/// log files (`hub.out.log`, a rotated `hub.out.log.1`).
fn is_hub_directory(dir: &Path, kind: Kind<'_>) -> bool {
    let plain = |p: &Path| std::fs::symlink_metadata(p).is_ok_and(|m| m.is_file());
    match kind {
        Kind::Data(layout) => {
            let file = |p: &Path| p.strip_prefix(&layout.data_dir).ok().map(|r| dir.join(r));
            let config = file(&layout.config).filter(|p| plain(p));
            let database = file(&layout.database).filter(|p| plain(p));
            config.is_some_and(|p| looks_like_hub_config(&p)) || database.is_some()
        }
        Kind::Logs => std::fs::read_dir(dir).is_ok_and(|entries| {
            entries.flatten().all(|e| {
                plain(&e.path())
                    && e.file_name()
                        .to_str()
                        .is_some_and(|n| n.ends_with(".log") || n.contains(".log."))
            })
        }),
    }
}

/// Removes one checked directory. Not following symlinks is `remove_dir_all`'s own rule.
fn delete_dir(dir: &Path) -> Result<(), CliError> {
    match std::fs::remove_dir_all(dir) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(CliError(format!("cannot delete {}: {e}", dir.display()))),
    }
}

/// Accepts exactly the certificate whose DER hashes to `pin`, as the phone does.
#[derive(Debug)]
struct Pin {
    pin: String,
    algorithms: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for Pin {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if token::hex(&token::sha256(end_entity)) == self.pin {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General("certificate pin mismatch".into()))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

/// A TCP stream whose every read and write ends by `deadline`: each one is given the time left
/// (at most `step`) and fails with `TimedOut` once it is spent, so a peer that keeps trickling
/// bytes cannot hold a reader past the deadline.
struct DeadlineStream {
    tcp: TcpStream,
    deadline: Instant,
    step: Duration,
}

impl DeadlineStream {
    fn arm(&self) -> std::io::Result<()> {
        let left = self.deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(std::io::Error::new(
                ErrorKind::TimedOut,
                "the readiness deadline passed",
            ));
        }
        let wait = Some(left.min(self.step));
        self.tcp.set_read_timeout(wait)?;
        self.tcp.set_write_timeout(wait)
    }
}

impl Read for DeadlineStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        self.arm()?;
        self.tcp.read(buf)
    }
}

impl Write for DeadlineStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.arm()?;
        self.tcp.write(buf)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.tcp.flush()
    }
}

/// The most of a `/readyz` answer that is read.
const READYZ_MAX_BYTES: u64 = 64 * 1024;

/// The status line of `GET /readyz` from `addr`, trusting only the certificate pinned by `pin`;
/// the connection, handshake and every read end by `deadline`.
pub fn readyz_status(addr: SocketAddr, pin: &str, deadline: Instant) -> std::io::Result<String> {
    readyz_over(addr, pin, deadline, |left| {
        TcpStream::connect_timeout(&addr, left.min(Duration::from_secs(2)))
    })
}

/// [`readyz_status`] over the connection `connect` gives, which it is asked for, with the time
/// left, only while the deadline has not passed.
pub(crate) fn readyz_over(
    addr: SocketAddr,
    pin: &str,
    deadline: Instant,
    connect: impl FnOnce(Duration) -> std::io::Result<TcpStream>,
) -> std::io::Result<String> {
    let provider = Arc::new(aws_lc_rs::default_provider());
    let verifier = Arc::new(Pin {
        pin: pin.to_owned(),
        algorithms: provider.signature_verification_algorithms,
    });
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(std::io::Error::other)?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    let name = ServerName::IpAddress(addr.ip().into());
    let conn = ClientConnection::new(Arc::new(config), name).map_err(std::io::Error::other)?;
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return Err(std::io::Error::new(
            ErrorKind::TimedOut,
            "the readiness deadline passed",
        ));
    }
    let tcp = connect(left)?;
    let stream = DeadlineStream {
        tcp,
        deadline,
        step: Duration::from_secs(5),
    };
    let mut tls = StreamOwned::new(conn, stream);
    tls.write_all(b"GET /readyz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n")?;
    let mut response = String::new();
    // A server closing without close_notify is still a complete answer for a status line.
    match tls.take(READYZ_MAX_BYTES).read_to_string(&mut response) {
        Ok(_) => {}
        Err(e) if e.kind() == ErrorKind::UnexpectedEof && !response.is_empty() => {}
        Err(e) => return Err(e),
    }
    Ok(response.lines().next().unwrap_or_default().to_owned())
}

/// Waits until the hub at `config` answers `/readyz` with 200, up to `timeout` measured on the
/// clock. The certificate appears on the hub's first start, so its absence is waited out too.
pub fn wait_ready(config: &Config, timeout: Duration) -> Result<(), CliError> {
    let deadline = Instant::now() + timeout;
    let addr = cli::probe_address(config.bind);
    let (cert, key) = tls::paths_for(&config.database);
    let mut last = "the hub has not created its certificate yet".to_owned();
    loop {
        if cert.exists() {
            match tls::load(&cert, &key) {
                Ok(identity) => match readyz_status(addr, &identity.pin(), deadline) {
                    Ok(line) if line.split_whitespace().nth(1) == Some("200") => return Ok(()),
                    Ok(line) => last = format!("/readyz answered {line:?}"),
                    Err(e) => last = format!("{addr}: {e}"),
                },
                Err(e) => last = e.to_string(),
            }
        }
        if Instant::now() >= deadline {
            return Err(CliError(format!(
                "the hub did not become ready within {} s ({last})",
                timeout.as_secs()
            )));
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

/// Where the log of a hub that runs as `installed` says is, for an error message.
pub fn log_hint(host: &Host, layout: &Layout, installed: &Installed) -> String {
    match &layout.log_dir {
        Some(logs) => format!("its log is {}", logs.join("hub.err.log").display()),
        None if *installed == Installed::SystemService => format!(
            "its log: sudo journalctl -u {} -e",
            system_unit_name(&host.user)
        ),
        None => format!("its log: journalctl --user -u {SYSTEMD_UNIT} -e"),
    }
}

/// `trackex-hub setup`: install, start, wait for readiness, print a pairing QR code.
pub fn run_setup(options: &SetupOptions, sys: &mut dyn System) -> Result<(), CliError> {
    let host = Host::current()?;
    let layout = Layout::for_host(&host);
    let exe = std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .map_err(|e| CliError(format!("cannot find this program's path: {e}")))?;
    let installed = install(&host, &layout, &exe, options, sys)?;
    match &installed {
        Installed::NeedsSudo { unit, command } => {
            println!(
                "This session cannot reach your systemd user manager, so the hub needs a system \
                 service that runs as {}. The unit is written to {}; install and start it with \
                 this one command, then run trackex-hub setup again for the pairing code:\n\n  \
                 {command}\n",
                host.user,
                unit.display()
            );
            return Ok(());
        }
        Installed::SystemService => {
            println!(
                "the hub runs as the system service {}",
                system_unit_name(&host.user)
            );
        }
        Installed::SystemServiceOutdated { unit, command } => {
            println!(
                "The hub runs as the system service {}, which is not confirmed to run the \
                 present binary and config. The unit is written to {}; install it and restart the \
                 hub with this one command, then run trackex-hub setup again for the pairing code:\n\n  \
                 {command}\n",
                system_unit_name(&host.user),
                unit.display()
            );
            return Ok(());
        }
        Installed::Service { changed: true } => {
            println!(
                "installed and started the hub service ({})",
                layout.service_file.display()
            );
        }
        Installed::Service { changed: false } => {
            println!(
                "the hub service is already installed ({})",
                layout.service_file.display()
            );
        }
    }
    let config = Config::load(&layout.config)
        .map_err(|e| CliError(format!("{}: {e}", layout.config.display())))?;
    eprintln!("trackex-hub: waiting for the hub at {}", config.hub_url());
    wait_ready(&config, READY_TIMEOUT)
        .map_err(|e| CliError(format!("{e}; {}", log_hint(&host, &layout, &installed))))?;
    println!("the hub is ready at {}", config.hub_url());
    cli::invite(&config, true, None)?;
    println!(
        "Next: scan the code with Trackex on the phone. Another code: trackex-hub invite --qr. \
         State: trackex-hub status. Remove: trackex-hub setup --uninstall (keeps the data)."
    );
    Ok(())
}

/// `trackex-hub setup --uninstall [--delete-data]`.
pub fn run_uninstall(delete_data: bool, sys: &mut dyn System) -> Result<(), CliError> {
    let host = Host::current()?;
    let layout = Layout::for_host(&host);
    let exe = std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .map_err(|e| CliError(format!("cannot find this program's path: {e}")))?;
    let done = uninstall(&host, &layout, &exe, delete_data, sys)?;
    if done.removed_service {
        println!(
            "stopped and removed the hub service ({})",
            layout.service_file.display()
        );
    } else {
        println!("no hub service was installed for this user");
    }
    if let Some(command) = &done.system_unit_command {
        println!("the hub also runs as a system service; remove it with:\n\n  {command}\n");
    }
    if done.deleted_data {
        println!("deleted {}", layout.data_dir.display());
    } else if layout.data_dir.exists() {
        println!(
            "kept the data in {} (setup --uninstall --delete-data removes it)",
            layout.data_dir.display()
        );
    }
    Ok(())
}

#[cfg(test)]
#[path = "setup_tests.rs"]
mod setup_tests;
