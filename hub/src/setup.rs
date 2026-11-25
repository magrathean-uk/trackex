//! `trackex-hub setup`: one command for a person at a computer. It writes a LAN config when none
//! exists, installs the hub as a per-user service (a LaunchAgent on macOS, a systemd user service
//! on Linux), starts it, waits for `GET /readyz` and prints a pairing QR code. Running it again
//! changes nothing that is already right, and restarts the hub only when its service definition
//! changed (a new binary version or path). `setup --uninstall` removes the service and keeps the
//! data unless `--delete-data`.
//!
//! The macOS service is the one the Trackex Hub menu-bar app installs (same label, data directory
//! and logs), so a computer runs one hub whichever way it was installed. One owner rule on both
//! sides: the service belongs to the copy of the hub its definition runs while that program still
//! exists. `setup` refuses a service another copy runs, and the app leaves a service `setup`
//! installed alone (`HubService.foreignOwner`); either takes over a definition whose program is
//! gone.

use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{WebPkiSupportedAlgorithms, ring};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, SignatureScheme, StreamOwned};

use crate::auth::token;
use crate::cli::{self, CliError};
use crate::config::Config;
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
<!-- trackex-hub {version}, written by `trackex-hub setup`; `trackex-hub setup --uninstall` removes it. -->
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
        version = env!("CARGO_PKG_VERSION"),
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
/// unit keeps to what works there; the private umask and the state checks protect the data.
pub fn systemd_unit(exe: &Path, layout: &Layout, system_user: Option<&str>) -> String {
    let exec = [
        systemd_quote(&exe.display().to_string()),
        "--config".to_owned(),
        systemd_quote(&layout.config.display().to_string()),
        "serve".to_owned(),
    ]
    .join(" ");
    let (user, after, wanted_by) = match system_user {
        Some(user) => (
            format!("User={user}\n"),
            "After=network-online.target\nWants=network-online.target\n",
            "multi-user.target",
        ),
        None => (String::new(), "", "default.target"),
    };
    format!(
        "# trackex-hub {version}, written by `trackex-hub setup`; \
         `trackex-hub setup --uninstall` removes it.\n\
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
         \n\
         [Install]\n\
         WantedBy={wanted_by}\n",
        version = env!("CARGO_PKG_VERSION"),
    )
}

/// The service definition `setup` writes for `layout`.
pub fn service_definition(exe: &Path, layout: &Layout) -> String {
    match layout.os {
        Os::MacOs => launch_agent_plist(exe, layout),
        Os::Linux => systemd_unit(exe, layout, None),
    }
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
    /// A system unit installed earlier with that sudo command runs the hub.
    SystemService,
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

/// Writes the config when missing, then installs and starts the service. Never touches an existing
/// config, database or certificate.
pub fn install(
    host: &Host,
    layout: &Layout,
    exe: &Path,
    options: &SetupOptions,
    sys: &mut dyn System,
) -> Result<Installed, CliError> {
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
    write_config_if_missing(layout, options)?;
    check_config_and_state(layout)?;
    match host.os {
        Os::MacOs => install_launch_agent(host, layout, exe, sys),
        Os::Linux => install_systemd(host, layout, exe, sys),
    }
}

/// Refuses a service definition that runs another copy of the hub which still exists (the Mac
/// app, or a second install): two installers fighting over one service helps nobody. A definition
/// whose program is gone (a moved or removed install) is replaced.
fn refuse_other_install(layout: &Layout, exe: &Path) -> Result<(), CliError> {
    let Ok(existing) = std::fs::read_to_string(&layout.service_file) else {
        return Ok(());
    };
    let Some(program) = service_program(&existing) else {
        return Ok(());
    };
    if same_file(&program, exe) || !program.exists() {
        return Ok(());
    }
    let by_app = program
        .to_str()
        .is_some_and(|p| p.ends_with(".app/Contents/MacOS/trackex-hub"));
    let remove = if by_app {
        "the Trackex Hub app runs it: use the app, or choose Remove Service in the app first"
    } else {
        "remove that service first with trackex-hub setup --uninstall"
    };
    Err(CliError(format!(
        "the hub service {} runs another copy of the hub ({}); {remove}, then run setup again",
        layout.service_file.display(),
        program.display()
    )))
}

fn same_file(a: &Path, b: &Path) -> bool {
    a == b || matches!((a.canonicalize(), b.canonicalize()), (Ok(a), Ok(b)) if a == b)
}

/// Runs `init` for the LAN shape when no config exists: the detected private address (or
/// `--advertise-host`) is advertised, and a private address of this computer is also the only
/// address the hub listens on.
fn write_config_if_missing(layout: &Layout, options: &SetupOptions) -> Result<(), CliError> {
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
        None => cli::detect_lan_address()?.to_string(),
    };
    let port = options.port.unwrap_or(cli::DEFAULT_PORT);
    let bind = cli::init_bind(&host, port, cli::is_local_address);
    cli::init(&layout.config, bind, &host, &layout.database)
}

/// The checks `serve` makes before it opens anything, made here so a config or state directory the
/// hub would refuse fails `setup` at once with the fix, instead of installing a service that
/// restarts in a loop and a 90 s wait for a hub that never becomes ready.
fn check_config_and_state(layout: &Layout) -> Result<(), CliError> {
    let config = Config::load(&layout.config)
        .map_err(|e| CliError(format!("{}: {e}", layout.config.display())))?;
    cli::check_private_state(&config.database)
        .map_err(|e| CliError(format!("setup did not install the service: {}", e.0)))
}

/// Writes `text` to `path` when it differs; true when it was written.
fn write_if_changed(path: &Path, text: &str) -> Result<bool, CliError> {
    if std::fs::read_to_string(path).is_ok_and(|old| old == text) {
        return Ok(false);
    }
    let failed = |e: std::io::Error| CliError(format!("cannot write {}: {e}", path.display()));
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(failed)?;
    }
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".new");
    let tmp = PathBuf::from(tmp);
    std::fs::write(&tmp, text).map_err(failed)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o644)).map_err(failed)?;
    }
    std::fs::rename(&tmp, path).map_err(failed)?;
    Ok(true)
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
    let changed = write_if_changed(&layout.service_file, &launch_agent_plist(exe, layout))?;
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

fn install_systemd(
    host: &Host,
    layout: &Layout,
    exe: &Path,
    sys: &mut dyn System,
) -> Result<Installed, CliError> {
    let system_name = system_unit_name(&host.user);
    let installed_system_unit = Path::new(SYSTEM_UNIT_DIR).join(&system_name);
    let user_manager = sys
        .run("systemctl", &["--user", "show-environment"])
        .is_ok_and(|r| r.success);
    if !user_manager {
        if installed_system_unit.exists() {
            return Ok(Installed::SystemService);
        }
        let unit = layout.data_dir.join(&system_name);
        write_if_changed(&unit, &systemd_unit(exe, layout, Some(&host.user)))?;
        let command = format!(
            "sudo sh -c 'install -m 0644 -o root -g root {} {SYSTEM_UNIT_DIR}/ && systemctl \
             daemon-reload && systemctl enable --now {system_name}'",
            sh_quote(&unit.display().to_string()).replace('\'', r"'\''"),
        );
        return Ok(Installed::NeedsSudo { unit, command });
    }
    let changed = write_if_changed(&layout.service_file, &systemd_unit(exe, layout, None))?;
    run_ok(sys, "systemctl", &["--user", "daemon-reload"])?;
    run_ok(sys, "systemctl", &["--user", "enable", SYSTEMD_UNIT])?;
    // A hub that crash-looped earlier (a port in use, a state mode the hub refused) has hit the
    // unit's start limit; until it is reset systemd refuses a start for the rest of the window.
    let _ = sys.run("systemctl", &["--user", "reset-failed", SYSTEMD_UNIT]);
    let action = if changed { "restart" } else { "start" };
    run_ok(sys, "systemctl", &["--user", action, SYSTEMD_UNIT])?;
    ensure_linger(host, sys);
    Ok(Installed::Service { changed })
}

/// A user service stops when its user logs out unless lingering is on. `loginctl enable-linger`
/// for oneself is allowed without sudo on most distributions; when it is not, the one sudo
/// command is printed and the hub still runs while the user is logged in.
fn ensure_linger(host: &Host, sys: &mut dyn System) {
    let lingering = sys
        .run("loginctl", &["show-user", &host.user, "--property=Linger"])
        .is_ok_and(|r| r.success && r.stdout.trim() == "Linger=yes");
    if lingering {
        return;
    }
    let enabled = sys
        .run("loginctl", &["enable-linger", &host.user])
        .is_ok_and(|r| r.success);
    if !enabled {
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

/// Whether the LaunchAgent is still loaded in launchd.
fn launchd_loaded(sys: &mut dyn System, target: &str) -> bool {
    sys.run("/bin/launchctl", &["print", target])
        .is_ok_and(|r| r.success)
}

/// Whether the systemd user unit is stopped: `is-active` answers non-zero for an inactive, failed
/// or unknown unit, and zero while it is active, (re)starting or reloading.
fn systemd_stopped(sys: &mut dyn System) -> bool {
    sys.run("systemctl", &["--user", "is-active", SYSTEMD_UNIT])
        .is_ok_and(|r| !r.success)
}

/// The error for `--delete-data` when the hub may still be running: deleting its database and
/// certificate under a live hub would leave it serving from deleted files.
fn refuse_delete(why: &str) -> CliError {
    CliError(format!(
        "{why}, so the data was not deleted; stop the hub and run setup --uninstall --delete-data \
         again"
    ))
}

/// Stops and removes the per-user service. The data stays unless `delete_data`, which first needs
/// the hub confirmed stopped and refuses (deleting nothing) when it cannot be.
pub fn uninstall(
    host: &Host,
    layout: &Layout,
    delete_data: bool,
    sys: &mut dyn System,
) -> Result<Uninstalled, CliError> {
    let had_service = layout.service_file.exists();
    match host.os {
        Os::MacOs => {
            let target = format!("gui/{}/{LAUNCHD_LABEL}", host.uid);
            if launchd_loaded(sys, &target) {
                run_ok(sys, "/bin/launchctl", &["bootout", &target])?;
                let timeout = sys.stop_timeout();
                let deadline = Instant::now() + timeout;
                while launchd_loaded(sys, &target) {
                    if Instant::now() >= deadline {
                        return Err(CliError(format!(
                            "the hub {target} did not stop within {} s{}",
                            timeout.as_secs(),
                            if delete_data {
                                ", so the data was not deleted"
                            } else {
                                ""
                            }
                        )));
                    }
                    std::thread::sleep(Duration::from_millis(200));
                }
            }
            remove_file(&layout.service_file)?;
            // Clears a disabled override left by a stop, so a later install starts normally.
            let _ = sys.run("/bin/launchctl", &["enable", &target]);
        }
        Os::Linux => {
            let user_manager = sys
                .run("systemctl", &["--user", "show-environment"])
                .is_ok_and(|r| r.success);
            if had_service && !user_manager && delete_data {
                return Err(refuse_delete(
                    "this session cannot reach your systemd user manager to stop the hub (run \
                     setup from your own login session, not through sudo or su)",
                ));
            }
            if user_manager && had_service {
                let stop = sys.run("systemctl", &["--user", "disable", "--now", SYSTEMD_UNIT]);
                let stopped = stop.is_ok_and(|r| r.success) && systemd_stopped(sys);
                if delete_data && !stopped {
                    return Err(refuse_delete(&format!(
                        "systemctl --user disable --now {SYSTEMD_UNIT} did not stop the hub \
                         (systemctl --user status {SYSTEMD_UNIT} shows why)"
                    )));
                }
            }
            remove_file(&layout.service_file)?;
            if user_manager && had_service {
                run_ok(sys, "systemctl", &["--user", "daemon-reload"])?;
            }
        }
    }
    let name = system_unit_name(&host.user);
    let system_unit = Path::new(SYSTEM_UNIT_DIR).join(&name);
    let system_unit_command = (host.os == Os::Linux && system_unit.exists()).then(|| {
        format!(
            "sudo sh -c 'systemctl disable --now {name} && rm {} && systemctl daemon-reload'",
            system_unit.display()
        )
    });
    if delete_data {
        if system_unit_command.is_some() {
            return Err(CliError(
                "the hub still runs as a system service; remove it with the sudo command below \
                 first, then delete the data"
                    .to_owned(),
            ));
        }
        delete_dir(&layout.data_dir, &host.home)?;
        if let Some(logs) = &layout.log_dir {
            delete_dir(logs, &host.home)?;
        }
    }
    Ok(Uninstalled {
        removed_service: had_service,
        system_unit_command,
        deleted_data: delete_data,
    })
}

fn remove_file(path: &Path) -> Result<(), CliError> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(CliError(format!("cannot remove {}: {e}", path.display()))),
    }
}

/// Deletes one of the hub's own directories below `home`; anything shallower is refused.
fn delete_dir(dir: &Path, home: &Path) -> Result<(), CliError> {
    let inside_home = dir.starts_with(home) && dir.components().count() > home.components().count();
    if !dir.is_absolute() || !inside_home || dir.components().count() < 4 {
        return Err(CliError(format!("refusing to delete {}", dir.display())));
    }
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

/// The status line of `GET /readyz` from `addr`, trusting only the certificate pinned by `pin`.
pub fn readyz_status(addr: SocketAddr, pin: &str) -> std::io::Result<String> {
    let provider = Arc::new(ring::default_provider());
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
    let tcp = TcpStream::connect_timeout(&addr, Duration::from_secs(2))?;
    tcp.set_read_timeout(Some(Duration::from_secs(5)))?;
    tcp.set_write_timeout(Some(Duration::from_secs(5)))?;
    let mut tls = StreamOwned::new(conn, tcp);
    tls.write_all(b"GET /readyz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n")?;
    let mut response = String::new();
    // A server closing without close_notify is still a complete answer for a status line.
    match tls.read_to_string(&mut response) {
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
                Ok(identity) => match readyz_status(addr, &identity.pin()) {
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

/// Where the hub's log is, for an error message.
fn log_hint(layout: &Layout) -> String {
    match &layout.log_dir {
        Some(logs) => format!("its log is {}", logs.join("hub.err.log").display()),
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
    match install(&host, &layout, &exe, options, sys)? {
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
        .map_err(|e| CliError(format!("{e}; {}", log_hint(&layout))))?;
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
    let done = uninstall(&host, &layout, delete_data, sys)?;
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
