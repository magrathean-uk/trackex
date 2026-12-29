//! `trackex-hub setup`: the service definitions per platform, idempotent installs, uninstall
//! keeping the data, and the command line. Services are driven through a recording fake, so
//! nothing here touches launchd or systemd.

use std::ffi::OsString;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};

use hub::cli::CliError;
use hub::cli::{self, Command};
use hub::setup::{
    self, Host, Installed, LAUNCHD_LABEL, Layout, Os, Ran, SYSTEMD_UNIT, SetupOptions, System,
};

/// A test's own temporary directory, removed with everything in it on drop.
struct Scratch(PathBuf);

impl std::ops::Deref for Scratch {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.0
    }
}

impl AsRef<Path> for Scratch {
    fn as_ref(&self) -> &Path {
        &self.0
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn scratch(tag: &str) -> Scratch {
    let dir = std::env::temp_dir().join(format!("trackex-setup-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    Scratch(dir.canonicalize().unwrap())
}

/// The layout for a fixture: system units are looked for in the test's own directory, never in the
/// computer's, where an installed hub would change what `setup` does.
fn fixture_layout(host: &Host) -> Layout {
    let mut layout = Layout::for_host(host);
    layout.system_unit_dir = host.home.join("etc-systemd-system");
    layout
}

/// The config and history bytes, to show that nothing truncated or replaced them.
fn kept(layout: &Layout) -> (Vec<u8>, Vec<u8>) {
    (
        std::fs::read(&layout.config).unwrap(),
        std::fs::read(&layout.database).unwrap(),
    )
}

/// Runs the printed sudo command in a shell whose `sudo`, `install` and `systemctl` are stand-ins,
/// so no service or system directory is touched. The `systemctl` step named `failing` fails.
#[cfg(unix)]
fn run_sudo_command(command: &str, failing: &str) -> bool {
    let script = format!(
        "sudo() {{ shift 2; eval \"$1\"; }}\n\
         install() {{ cp \"$7\" \"$8\"; }}\n\
         systemctl() {{ [ \"$1\" != \"$FAILING\" ]; }}\n\
         {command}\n"
    );
    std::process::Command::new("/bin/sh")
        .args(["-c", &script])
        .env("FAILING", failing)
        .status()
        .unwrap()
        .success()
}

fn host(os: Os, home: &Path) -> Host {
    Host {
        os,
        home: home.to_path_buf(),
        xdg_data_home: None,
        xdg_config_home: None,
        uid: 501,
        user: "tester".to_owned(),
    }
}

/// A fake binary standing in for the installed `trackex-hub`.
fn exe(dir: &Path) -> PathBuf {
    let bin = dir.join("venv/bin/trackex-hub");
    std::fs::create_dir_all(bin.parent().unwrap()).unwrap();
    std::fs::write(&bin, "#!/bin/sh\n").unwrap();
    bin
}

/// The private address the fake computer holds (nothing is bound by these tests).
const LAN: &str = "192.168.77.20";

fn options() -> SetupOptions {
    SetupOptions {
        port: Some(18443),
        advertise_host: Some(LAN.to_owned()),
    }
}

/// Records every command; a command whose line starts with one of `failing` fails. It also keeps
/// the little service state the stop and restart paths depend on.
#[derive(Default)]
struct Fake {
    calls: Vec<String>,
    failing: Vec<&'static str>,
    stdout: Vec<(&'static str, &'static str)>,
    systemd: bool,
    /// launchd: booted out and not bootstrapped again, so `print` fails.
    unloaded: bool,
    /// The hub ignores a stop: `bootout` and `disable --now` succeed but leave it running.
    stuck: bool,
    /// systemd: the unit was stopped, so `is-active` fails.
    unit_stopped: bool,
    /// systemd: the unit hit its start limit; start and restart fail until `reset-failed`.
    start_limit_hit: bool,
    /// No private LAN address on this computer (the fake holds [`LAN`] otherwise).
    no_lan: bool,
}

impl Fake {
    fn linux() -> Self {
        Self {
            systemd: true,
            stdout: vec![("loginctl show-user", "Linger=yes\n")],
            ..Self::default()
        }
    }

    fn take(&mut self) -> Vec<String> {
        std::mem::take(&mut self.calls)
    }
}

impl System for Fake {
    fn run(&mut self, program: &str, args: &[&str]) -> std::io::Result<Ran> {
        let line = format!("{program} {}", args.join(" "));
        let mut success = !self.failing.iter().any(|f| line.starts_with(f));
        let is = |prefix: &str| line.starts_with(prefix);
        if is("/bin/launchctl print") && self.unloaded {
            success = false;
        } else if is("/bin/launchctl bootout") && success && !self.stuck {
            self.unloaded = true;
        } else if is("/bin/launchctl bootstrap") && success {
            self.unloaded = false;
        } else if is("systemctl --user disable --now") && success && !self.stuck {
            self.unit_stopped = true;
        } else if is("systemctl --user reset-failed") {
            self.start_limit_hit = false;
        } else if is("systemctl --user start") || is("systemctl --user restart") {
            if self.start_limit_hit {
                success = false;
            } else if success {
                self.unit_stopped = false;
            }
        } else if is("systemctl --user is-active") && self.unit_stopped {
            success = false;
        }
        let failed = self.failing.iter().any(|f| line.starts_with(f));
        let mut stdout = self
            .stdout
            .iter()
            .find(|(prefix, _)| line.starts_with(prefix))
            .map_or(String::new(), |(_, out)| (*out).to_owned());
        // launchctl answers 113 for a job it does not have; any other failure is just a failure.
        let code = if success {
            0
        } else if is("/bin/launchctl print") && !failed {
            113
        } else {
            1
        };
        if is("systemctl --user is-active") && !failed {
            stdout = if self.unit_stopped {
                "inactive\n"
            } else {
                "active\n"
            }
            .to_owned();
        }
        self.calls.push(line);
        Ok(Ran {
            success,
            code: Some(code),
            stdout,
            stderr: String::new(),
        })
    }

    fn lan_address(&self) -> Result<IpAddr, CliError> {
        if self.no_lan {
            Err(CliError("no LAN address".to_owned()))
        } else {
            Ok(LAN.parse().unwrap())
        }
    }

    fn is_local_address(&self, ip: IpAddr) -> bool {
        ip.is_loopback() || (!self.no_lan && ip == LAN.parse::<IpAddr>().unwrap())
    }

    fn systemd_running(&self) -> bool {
        self.systemd
    }

    fn stop_timeout(&self) -> std::time::Duration {
        std::time::Duration::from_secs(1)
    }
}

#[cfg(unix)]
fn mode(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).unwrap().permissions().mode() & 0o777
}

#[test]
fn setup_layout_per_platform() {
    let home = Path::new("/Users/ann");
    let mac = Layout::for_host(&host(Os::MacOs, home));
    assert_eq!(
        mac.config,
        home.join("Library/Application Support/Trackex Hub/config.toml")
    );
    assert_eq!(
        mac.database,
        home.join("Library/Application Support/Trackex Hub/trackex.sqlite")
    );
    assert_eq!(
        mac.service_file,
        home.join("Library/LaunchAgents/com.magrathean.trackex.hub.plist")
    );
    assert_eq!(mac.log_dir, Some(home.join("Library/Logs/Trackex Hub")));

    let home = Path::new("/home/ann");
    let linux = Layout::for_host(&host(Os::Linux, home));
    assert_eq!(
        linux.config,
        home.join(".local/share/trackex-hub/config.toml")
    );
    assert_eq!(
        linux.service_file,
        home.join(".config/systemd/user/trackex-hub.service")
    );
    assert_eq!(linux.log_dir, None);

    let mut xdg = host(Os::Linux, home);
    xdg.xdg_data_home = Some(PathBuf::from("/data/ann"));
    xdg.xdg_config_home = Some(PathBuf::from("/conf/ann"));
    let xdg = Layout::for_host(&xdg);
    assert_eq!(
        xdg.database,
        Path::new("/data/ann/trackex-hub/trackex.sqlite")
    );
    assert_eq!(
        xdg.service_file,
        Path::new("/conf/ann/systemd/user/trackex-hub.service")
    );
}

#[test]
fn setup_launch_agent_matches_the_mac_app() {
    let home = Path::new("/Users/a&b");
    let layout = Layout::for_host(&host(Os::MacOs, home));
    let exe = Path::new("/Users/a&b/.local/pipx/venvs/trackex-hub/bin/trackex-hub");
    let plist = setup::launch_agent_plist(exe, &layout);
    for want in [
        format!("<string>{LAUNCHD_LABEL}</string>"),
        "<string>/Users/a&amp;b/.local/pipx/venvs/trackex-hub/bin/trackex-hub</string>".to_owned(),
        "<string>--config</string>".to_owned(),
        "<string>/Users/a&amp;b/Library/Application Support/Trackex Hub/config.toml</string>"
            .to_owned(),
        "<string>serve</string>".to_owned(),
        "<key>SuccessfulExit</key>\n\t\t<false/>".to_owned(),
        "<key>RunAtLoad</key>\n\t<true/>".to_owned(),
        "<key>Umask</key>\n\t<integer>63</integer>".to_owned(),
        "<string>/Users/a&amp;b/Library/Logs/Trackex Hub/hub.err.log</string>".to_owned(),
        format!("trackex-hub {}", env!("CARGO_PKG_VERSION")),
    ] {
        assert!(plist.contains(&want), "missing {want:?} in\n{plist}");
    }
    assert_eq!(setup::service_program(&plist).as_deref(), Some(exe));
    // The Mac app's keep-awake form: the hub after `caffeinate -i`.
    let awake = plist.replace(
        "<array>\n",
        "<array>\n\t\t<string>/usr/bin/caffeinate</string>\n\t\t<string>-i</string>\n",
    );
    assert_ne!(awake, plist);
    assert_eq!(setup::service_program(&awake).as_deref(), Some(exe));

    // launchd's own parser accepts it.
    if Path::new("/usr/bin/plutil").exists() {
        let dir = scratch("plutil");
        let file = dir.join("agent.plist");
        std::fs::write(&file, &plist).unwrap();
        let lint = std::process::Command::new("/usr/bin/plutil")
            .arg("-lint")
            .arg(&file)
            .output()
            .unwrap();
        assert!(lint.status.success(), "{lint:?}");
    }
}

#[test]
fn setup_systemd_units_quote_paths_and_differ_by_kind() {
    let home = Path::new("/home/a b");
    let layout = Layout::for_host(&host(Os::Linux, home));
    let exe = Path::new("/home/a b/odd \"%$\\dir/trackex-hub");
    let user = setup::systemd_unit(exe, &layout, None);
    assert!(
        user.contains(
            "ExecStart=\"/home/a b/odd \\\"%%$$\\\\dir/trackex-hub\" --config \
             \"/home/a b/.local/share/trackex-hub/config.toml\" serve\n"
        ),
        "{user}"
    );
    assert!(user.contains("WantedBy=default.target\n"), "{user}");
    assert!(user.contains("UMask=0077\n"), "{user}");
    assert!(user.contains("Restart=on-failure\n"), "{user}");
    assert!(!user.contains("User="), "{user}");
    assert!(!user.contains("network-online"), "{user}");
    assert_eq!(setup::service_program(&user).as_deref(), Some(exe));

    let system = setup::systemd_unit(exe, &layout, Some("ann"));
    assert!(system.contains("\nUser=ann\n"), "{system}");
    assert!(system.contains("WantedBy=multi-user.target\n"), "{system}");
    assert!(system.contains("After=network-online.target\n"), "{system}");
    // The system unit is confined; the file system is read-only outside the hub's own folder.
    for setting in [
        "\nCapabilityBoundingSet=\n",
        "\nPrivateDevices=true\n",
        "\nProtectSystem=strict\n",
        "\nReadWritePaths=\"-/home/a b/.local/share/trackex-hub\"\n",
    ] {
        assert!(system.contains(setting), "missing {setting:?} in\n{system}");
        assert!(!user.contains(setting), "{user}");
    }
}

/// A database kept elsewhere stays writable for the confined system service.
#[test]
fn setup_system_unit_can_write_the_database_the_config_names() {
    let home = scratch("unit-database");
    let layout = Layout::for_host(&host(Os::Linux, &home));
    std::fs::create_dir_all(&layout.data_dir).unwrap();
    std::fs::write(
        &layout.config,
        "bind = \"192.168.77.20:8443\"\ndatabase = \"/srv/100%/hub/trackex.sqlite\"\n",
    )
    .unwrap();
    let unit = setup::systemd_unit(Path::new("/opt/hub"), &layout, Some("ann"));
    let line = unit
        .lines()
        .find(|line| line.starts_with("ReadWritePaths="))
        .unwrap();
    assert!(line.ends_with(" \"-/srv/100%%/hub\""), "{line}");
}

/// SQLite keeps the sidecars of a linked database beside the file the link leads to, and `pre-upgrade`
/// can be a link as well, so those folders are writable for the confined system service.
#[cfg(unix)]
#[test]
fn setup_system_unit_can_write_a_database_behind_a_link() {
    let home = scratch("unit-link");
    let layout = Layout::for_host(&host(Os::Linux, &home));
    let disk = home.join("disk");
    std::fs::create_dir_all(&disk).unwrap();
    std::fs::create_dir_all(&layout.data_dir).unwrap();
    std::fs::write(disk.join("trackex.sqlite"), "").unwrap();
    std::os::unix::fs::symlink(disk.join("trackex.sqlite"), &layout.database).unwrap();
    let copies = home.join("copies");
    std::fs::create_dir_all(&copies).unwrap();
    std::os::unix::fs::symlink(&copies, layout.data_dir.join("pre-upgrade")).unwrap();
    std::fs::write(
        &layout.config,
        format!(
            "bind = \"192.168.77.20:8443\"\ndatabase = \"{}\"\n",
            layout.database.display()
        ),
    )
    .unwrap();
    let unit = setup::systemd_unit(Path::new("/opt/hub"), &layout, Some("ann"));
    let line = unit
        .lines()
        .find(|line| line.starts_with("ReadWritePaths="))
        .unwrap();
    for dir in [&disk, &copies] {
        assert!(line.contains(&format!("\"-{}\"", dir.display())), "{line}");
    }
}

/// The hub accepts connections from the network, so `setup` never makes a service of it for root.
#[test]
fn setup_refuses_root_before_it_writes_anything() {
    let home = scratch("root");
    let root = Host {
        uid: 0,
        user: "root".to_owned(),
        ..host(Os::Linux, &home)
    };
    let layout = fixture_layout(&root);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    let error = setup::install(&root, &layout, &exe, &options(), &mut fake)
        .unwrap_err()
        .to_string();
    assert!(error.contains("ordinary user"), "{error}");
    assert!(error.contains("Debian package"), "{error}");
    assert!(fake.take().is_empty());
    assert!(!layout.data_dir.exists());
}

/// A hub that does not start is explained by the log its own kind of service writes.
#[test]
fn setup_names_the_log_of_the_service_that_runs() {
    let home = Path::new("/home/tester");
    let linux = host(Os::Linux, home);
    let layout = Layout::for_host(&linux);
    let hint = |installed: &Installed| setup::log_hint(&linux, &layout, installed);
    let user = hint(&Installed::Service { changed: true });
    assert!(
        user.contains("journalctl --user -u trackex-hub.service"),
        "{user}"
    );
    let system = hint(&Installed::SystemService);
    assert!(
        system.contains("sudo journalctl -u trackex-hub-tester.service"),
        "{system}"
    );
}

#[test]
#[cfg(unix)]
fn setup_mac_install_is_idempotent_and_restarts_only_on_change() {
    let home = scratch("mac");
    let host = host(Os::MacOs, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let target = format!("gui/501/{LAUNCHD_LABEL}");

    // First run: config, private state and logs, plist, then a bootstrap of the unloaded job.
    let mut fake = Fake {
        failing: vec!["/bin/launchctl print"],
        ..Fake::default()
    };
    let first = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    assert_eq!(first, Installed::Service { changed: true });
    assert_eq!(
        fake.take(),
        vec![
            format!("/bin/launchctl print {target}"),
            format!("/bin/launchctl enable {target}"),
            format!(
                "/bin/launchctl bootstrap gui/501 {}",
                layout.service_file.display()
            ),
        ]
    );
    let config = std::fs::read_to_string(&layout.config).unwrap();
    assert!(config.contains("lan = true"), "{config}");
    assert!(
        config.contains("advertise_host = \"192.168.77.20\""),
        "{config}"
    );
    assert!(config.contains(":18443"), "{config}");
    assert_eq!(mode(&layout.data_dir), 0o700);
    assert_eq!(mode(layout.log_dir.as_ref().unwrap()), 0o700);
    assert_eq!(mode(&layout.service_file), 0o600);
    let plist = std::fs::read_to_string(&layout.service_file).unwrap();
    assert_eq!(plist, setup::launch_agent_plist(&exe, &layout));

    // Second run, the job loaded: nothing rewritten, no restart, the config untouched even with
    // other options.
    fake.failing.clear();
    let other = SetupOptions {
        port: Some(9999),
        advertise_host: Some("10.1.1.1".to_owned()),
    };
    let again = setup::install(&host, &layout, &exe, &other, &mut fake).unwrap();
    assert_eq!(again, Installed::Service { changed: false });
    assert_eq!(
        fake.take(),
        vec![
            format!("/bin/launchctl print {target}"),
            format!("/bin/launchctl enable {target}"),
            format!("/bin/launchctl kickstart {target}"),
        ]
    );
    assert_eq!(std::fs::read_to_string(&layout.config).unwrap(), config);

    // An older definition (an upgrade): rewritten, stopped and started again.
    std::fs::write(&layout.service_file, plist.replace("serve", "serve-old")).unwrap();
    let upgraded = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    assert_eq!(upgraded, Installed::Service { changed: true });
    assert_eq!(
        fake.take(),
        vec![
            format!("/bin/launchctl print {target}"),
            format!("/bin/launchctl bootout {target}"),
            format!("/bin/launchctl enable {target}"),
            format!(
                "/bin/launchctl bootstrap gui/501 {}",
                layout.service_file.display()
            ),
        ]
    );
    assert_eq!(
        std::fs::read_to_string(&layout.service_file).unwrap(),
        plist
    );
}

#[test]
fn setup_refuses_a_service_another_copy_runs_and_replaces_a_stale_one() {
    let home = scratch("other");
    let host = host(Os::MacOs, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let app = home.join("Applications/Trackex Hub.app/Contents/MacOS/trackex-hub");
    std::fs::create_dir_all(app.parent().unwrap()).unwrap();
    std::fs::write(&app, "").unwrap();
    std::fs::create_dir_all(layout.service_file.parent().unwrap()).unwrap();
    std::fs::write(
        &layout.service_file,
        setup::launch_agent_plist(&app, &layout),
    )
    .unwrap();

    let mut fake = Fake::default();
    let refused = setup::install(&host, &layout, &exe, &options(), &mut fake)
        .unwrap_err()
        .to_string();
    assert!(refused.contains("Trackex Hub app"), "{refused}");
    assert!(fake.calls.is_empty(), "{:?}", fake.calls);
    assert!(!layout.config.exists(), "nothing is written when refused");

    // The other copy is gone (a moved app, a removed venv): its definition is replaced.
    std::fs::remove_file(&app).unwrap();
    let installed = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    assert_eq!(installed, Installed::Service { changed: true });
    assert_eq!(
        setup::service_program(&std::fs::read_to_string(&layout.service_file).unwrap()).as_deref(),
        Some(exe.as_path())
    );
}

#[test]
fn setup_linux_user_service_is_idempotent_and_lingers() {
    let home = scratch("linux");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let unit = SYSTEMD_UNIT;

    let mut fake = Fake::linux();
    let first = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    assert_eq!(first, Installed::Service { changed: true });
    assert_eq!(
        fake.take(),
        vec![
            "systemctl --user show-environment".to_owned(),
            "systemctl --user daemon-reload".to_owned(),
            format!("systemctl --user enable {unit}"),
            format!("systemctl --user reset-failed {unit}"),
            format!("systemctl --user restart {unit}"),
            "loginctl show-user tester --property=Linger".to_owned(),
        ]
    );
    assert_eq!(
        std::fs::read_to_string(&layout.service_file).unwrap(),
        setup::systemd_unit(&exe, &layout, None)
    );
    assert!(layout.config.exists());

    // Again: no restart. Lingering off and not allowed without sudo: warned, not fatal.
    fake.stdout = vec![("loginctl show-user", "Linger=no\n")];
    fake.failing = vec!["loginctl enable-linger"];
    let again = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    assert_eq!(again, Installed::Service { changed: false });
    assert_eq!(
        fake.take(),
        vec![
            "systemctl --user show-environment".to_owned(),
            "systemctl --user daemon-reload".to_owned(),
            format!("systemctl --user enable {unit}"),
            format!("systemctl --user reset-failed {unit}"),
            format!("systemctl --user start {unit}"),
            "loginctl show-user tester --property=Linger".to_owned(),
            "loginctl enable-linger tester".to_owned(),
        ]
    );

    // A failing systemctl is reported, not swallowed.
    fake.failing = vec!["systemctl --user start"];
    let failed = setup::install(&host, &layout, &exe, &options(), &mut fake)
        .unwrap_err()
        .to_string();
    assert!(failed.contains("systemctl --user start"), "{failed}");
}

#[test]
fn setup_linux_without_systemd_or_user_manager() {
    let home = scratch("nosystemd");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);

    let mut fake = Fake::default();
    let error = setup::install(&host, &layout, &exe, &options(), &mut fake)
        .unwrap_err()
        .to_string();
    assert!(error.contains("/etc/wsl.conf"), "{error}");
    assert!(error.contains("serve"), "{error}");
    assert!(!layout.config.exists());

    // systemd runs but this session has no user manager: a system unit and one sudo command.
    let mut fake = Fake {
        failing: vec!["systemctl --user"],
        ..Fake::linux()
    };
    let Installed::NeedsSudo { unit, command } =
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap()
    else {
        panic!("expected NeedsSudo");
    };
    assert_eq!(unit, layout.data_dir.join("trackex-hub-tester.service"));
    assert!(
        std::fs::read_to_string(&unit)
            .unwrap()
            .contains("\nUser=tester\n")
    );
    assert!(command.starts_with("sudo sh -c '"), "{command}");
    assert!(
        command.contains(
            "systemctl enable trackex-hub-tester.service && systemctl restart \
             trackex-hub-tester.service"
        ),
        "{command}"
    );
    assert!(command.contains(&unit.display().to_string()), "{command}");
    assert!(!layout.service_file.exists());
}

#[test]
fn setup_uninstall_keeps_the_data_unless_asked() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("uninstall-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic history").unwrap();
        let before = kept(&layout);
        fake.take();

        let done = setup::uninstall(&host, &layout, &exe, false, &mut fake).unwrap();
        assert!(done.removed_service && !done.deleted_data);
        assert!(!layout.service_file.exists());
        assert_eq!(kept(&layout), before, "{os:?}");
        let calls = fake.take();
        match os {
            Os::MacOs => assert!(
                calls.contains(&format!("/bin/launchctl bootout gui/501/{LAUNCHD_LABEL}")),
                "{calls:?}"
            ),
            Os::Linux => assert_eq!(
                calls,
                vec![
                    "systemctl --user show-environment".to_owned(),
                    format!("systemctl --user disable --now {SYSTEMD_UNIT}"),
                    format!("systemctl --user is-active {SYSTEMD_UNIT}"),
                    "systemctl --user daemon-reload".to_owned(),
                ]
            ),
        }

        // Again: nothing installed, nothing fails, the data still there.
        let again = setup::uninstall(&host, &layout, &exe, false, &mut fake).unwrap();
        assert!(!again.removed_service);
        assert_eq!(kept(&layout), before, "{os:?}: repeated");

        // A refused deletion changes nothing either.
        let held = cli::lock_database(&layout.database).unwrap();
        assert!(setup::uninstall(&host, &layout, &exe, true, &mut fake).is_err());
        assert_eq!(kept(&layout), before, "{os:?}: refused");
        drop(held);

        // --delete-data removes the data directory (and the Mac logs), nothing else in home.
        let done = setup::uninstall(&host, &layout, &exe, true, &mut fake).unwrap();
        assert!(done.deleted_data);
        assert!(!layout.data_dir.exists());
        if let Some(logs) = &layout.log_dir {
            assert!(!logs.exists());
        }
        assert!(exe.exists(), "the program itself is pipx's to remove");
    }
}

#[test]
fn setup_rerun_after_a_crash_loop_resets_the_start_limit() {
    let home = scratch("startlimit");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();

    // The hub crash-looped into systemd's start limit; the cause is fixed and setup runs again.
    fake.start_limit_hit = true;
    let again = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    assert_eq!(again, Installed::Service { changed: false });
    let calls = fake.take();
    let reset = calls
        .iter()
        .position(|c| c == &format!("systemctl --user reset-failed {SYSTEMD_UNIT}"));
    let start = calls
        .iter()
        .position(|c| c == &format!("systemctl --user start {SYSTEMD_UNIT}"));
    assert!(
        matches!((reset, start), (Some(r), Some(s)) if r < s),
        "{calls:?}"
    );
}

#[test]
#[cfg(unix)]
fn setup_refuses_open_state_before_installing_the_service() {
    use std::os::unix::fs::PermissionsExt;
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("openstate-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        // An older install left the state directory open to other users.
        std::fs::remove_file(&layout.service_file).unwrap();
        std::fs::set_permissions(&layout.data_dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        fake.take();

        let error = setup::install(&host, &layout, &exe, &options(), &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("chmod 700"), "{error}");
        assert!(
            error.contains(&layout.data_dir.display().to_string()),
            "{error}"
        );
        assert!(
            fake.calls.is_empty(),
            "no service touched: {:?}",
            fake.calls
        );
        assert!(!layout.service_file.exists(), "no service installed");
    }
}

#[test]
fn setup_delete_data_needs_the_hub_stopped_first() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("stuck-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic history").unwrap();
        let before = kept(&layout);

        // The stop is accepted but the hub keeps running: nothing is deleted, and why is said.
        fake.stuck = true;
        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("nothing was removed"), "{error}");
        assert_eq!(kept(&layout), before, "{os:?}: stop not confirmed");

        // The stop itself fails.
        fake.stuck = false;
        fake.failing = vec!["/bin/launchctl bootout", "systemctl --user disable"];
        assert!(setup::uninstall(&host, &layout, &exe, true, &mut fake).is_err());
        assert_eq!(kept(&layout), before, "{os:?}: after a failed stop");
        fake.failing.clear();

        if os == Os::Linux {
            // No user manager to stop it with (a sudo or su shell).
            fake.failing = vec!["systemctl --user"];
            let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
                .unwrap_err()
                .to_string();
            assert!(error.contains("user manager"), "{error}");
            assert_eq!(kept(&layout), before, "no user manager");
            assert!(layout.service_file.exists());
            fake.failing.clear();
        }

        // Stopped for real: the data goes.
        let done = setup::uninstall(&host, &layout, &exe, true, &mut fake).unwrap();
        assert!(done.deleted_data && !layout.data_dir.exists());
    }
}

#[test]
/// The home folder, a direct child of it and a directory outside it are each refused with their
/// own reason.
fn setup_delete_data_refuses_a_directory_outside_home() {
    let home = scratch("refuse");
    let host = host(Os::Linux, &home);
    let mut layout = fixture_layout(&host);
    layout.data_dir = home.to_path_buf();
    let error = setup::uninstall(&host, &layout, &exe(&home), true, &mut Fake::linux())
        .unwrap_err()
        .to_string();
    assert!(error.contains("refusing to delete"), "{error}");
    assert!(error.contains("directly inside it"), "{error}");
    assert!(
        !error.contains("outside"),
        "a home folder is not outside home: {error}"
    );
    assert!(home.exists());

    // A direct child of home gets the same reason, not "outside home".
    layout.data_dir = home.join("trackex-hub");
    std::fs::create_dir(&layout.data_dir).unwrap();
    std::fs::write(layout.data_dir.join("keep"), "x").unwrap();
    let error = setup::uninstall(&host, &layout, &exe(&home), true, &mut Fake::linux())
        .unwrap_err()
        .to_string();
    assert!(error.contains("directly inside it"), "{error}");
    assert!(!error.contains("outside"), "{error}");
    assert!(layout.data_dir.join("keep").exists());

    // A directory outside home says so.
    let elsewhere = scratch("refuse-elsewhere");
    layout.data_dir = elsewhere.join("a/b");
    let error = setup::uninstall(&host, &layout, &exe(&home), true, &mut Fake::linux())
        .unwrap_err()
        .to_string();
    assert!(error.contains("outside the home folder"), "{error}");
}

/// A real directory of the right depth that is not the hub's (a checkout that happens to have the
/// hub's name) is refused as "not a hub directory", with the service untouched.
#[test]
fn setup_delete_data_refuses_a_directory_that_is_not_the_hubs() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("notmine-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        // Whatever sat at the path before is now a different tree: a checkout, no config, no db.
        std::fs::remove_dir_all(&layout.data_dir).unwrap();
        std::fs::create_dir_all(layout.data_dir.join("src")).unwrap();
        std::fs::write(layout.data_dir.join("src/main.rs"), "fn main() {}").unwrap();
        fake.take();
        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("not a hub directory"), "{os:?}: {error}");
        assert!(fake.calls.is_empty(), "{os:?}: {:?}", fake.calls);
        assert!(layout.data_dir.join("src/main.rs").exists());
        assert!(layout.service_file.exists());
    }
}

/// The Mac log directory is only deleted when it holds nothing but plain `.log` files.
#[test]
fn setup_delete_data_refuses_a_log_directory_with_other_content() {
    let home = scratch("notlogs");
    let host = host(Os::MacOs, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    let logs = layout.log_dir.clone().unwrap();
    std::fs::create_dir_all(logs.join("notes")).unwrap();
    std::fs::write(logs.join("notes/todo.txt"), "x").unwrap();
    fake.take();
    let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
        .unwrap_err()
        .to_string();
    assert!(error.contains("not a hub directory"), "{error}");
    assert!(fake.calls.is_empty() && layout.database.parent().unwrap().exists());
    assert!(logs.join("notes/todo.txt").exists());
}

/// Review blocker: the home folders are relocated (`~/.local/share` points at `~/src`, which
/// holds a checkout named like the hub's directory). Its leaf is a real directory two levels
/// below home, but a component on the way is a redirect, so nothing is deleted.
#[test]
#[cfg(unix)]
fn setup_delete_data_refuses_a_redirect_to_another_tree_inside_home() {
    let home = scratch("redirect-inside");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    let checkout = home.join("src/trackex-hub");
    std::fs::create_dir_all(checkout.join(".git")).unwrap();
    // The checkout holds a hub-looking config and database, so only the redirect can refuse it.
    std::fs::write(checkout.join("config.toml"), "database = \"x\"\n").unwrap();
    std::fs::write(checkout.join("trackex.sqlite"), "x").unwrap();
    std::fs::remove_dir_all(home.join(".local/share")).unwrap();
    std::os::unix::fs::symlink(home.join("src"), home.join(".local/share")).unwrap();
    fake.take();

    let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
        .unwrap_err()
        .to_string();
    assert!(error.contains("redirect"), "{error}");
    assert!(fake.calls.is_empty(), "{:?}", fake.calls);
    assert!(checkout.join(".git").exists() && checkout.join("trackex.sqlite").exists());
}

/// An installed layout whose first directory below home (`Library` or `.local`) is moved outside
/// home and replaced by a symlink to it: every removal target resolves outside the home tree.
#[cfg(unix)]
fn install_behind_a_link(os: Os, tag: &str) -> (Scratch, Scratch, Host, Layout, PathBuf, Fake) {
    let home = scratch(&format!("{tag}-{os:?}"));
    let outside = scratch(&format!("{tag}-outside-{os:?}"));
    let host = host(os, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    std::fs::write(&layout.database, "history").unwrap();
    let first = layout
        .data_dir
        .strip_prefix(&home)
        .unwrap()
        .components()
        .next()
        .unwrap();
    let linked = home.join(first);
    let moved = outside.join("moved");
    std::fs::rename(&linked, &moved).unwrap();
    std::os::unix::fs::symlink(&moved, &linked).unwrap();
    // The service file may live under the moved tree too; it still has to be there afterwards.
    fake.take();
    (home, outside, host, layout, exe, fake)
}

/// #104: a data directory that resolves outside home (a link above it) is refused before the
/// service or any data changes.
#[test]
#[cfg(unix)]
fn setup_delete_data_refuses_a_target_that_resolves_outside_home() {
    for os in [Os::MacOs, Os::Linux] {
        let (_home, outside, host, layout, exe, mut fake) = install_behind_a_link(os, "linked");
        let moved = outside.join("moved");
        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("refusing to delete"), "{os:?}: {error}");
        assert!(error.contains("redirect"), "{os:?}: {error}");
        assert!(
            fake.calls.is_empty(),
            "{os:?}: service touched: {:?}",
            fake.calls
        );
        assert!(layout.database.exists(), "{os:?}: data deleted");
        assert!(layout.service_file.exists(), "{os:?}: service removed");
        assert!(moved.exists());
    }
}

/// #104: a data or log directory that is itself a link is refused, even when it points inside
/// home, and nothing else is changed.
#[test]
#[cfg(unix)]
fn setup_delete_data_refuses_a_linked_data_or_log_directory() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("leaf-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "history").unwrap();
        let mut dirs = vec![layout.data_dir.clone()];
        dirs.extend(layout.log_dir.clone());
        for dir in dirs {
            let real = home.join("kept-real");
            std::fs::create_dir_all(&real).unwrap();
            std::fs::write(real.join("precious"), "x").unwrap();
            let stash = home.join("stash");
            if dir.exists() {
                std::fs::rename(&dir, &stash).unwrap();
            }
            std::fs::create_dir_all(dir.parent().unwrap()).unwrap();
            std::os::unix::fs::symlink(&real, &dir).unwrap();
            fake.take();
            let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
                .unwrap_err()
                .to_string();
            assert!(error.contains("refusing to delete"), "{os:?}: {error}");
            assert!(fake.calls.is_empty(), "{os:?}: {:?}", fake.calls);
            assert!(real.join("precious").exists());
            std::fs::remove_file(&dir).unwrap();
            if stash.exists() {
                std::fs::rename(&stash, &dir).unwrap();
            }
            std::fs::remove_dir_all(&real).unwrap();
        }
    }
}

/// #117: the lock outlives the tree it guards. A start or migration that arrives after the tree
/// is gone (the old lock file unlinked) still finds the database held.
#[test]
#[cfg(unix)]
fn setup_removal_lock_survives_the_removed_tree() {
    let home = scratch("lockoutlives");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe(&home), &options(), &mut fake).unwrap();
    std::fs::write(&layout.database, "history").unwrap();

    let held = match cli::try_lock_database_for_removal(&layout.database).unwrap() {
        cli::LockAttempt::Locked(lock) => lock,
        cli::LockAttempt::Busy(path) => panic!("busy: {}", path.display()),
    };
    let outer = held.outer().unwrap().to_path_buf();
    assert!(
        !outer.starts_with(&layout.data_dir),
        "the lock lies in the tree it removes"
    );
    std::fs::remove_dir_all(&layout.data_dir).unwrap();
    std::fs::create_dir_all(&layout.data_dir).unwrap();
    assert!(
        cli::lock_database(&layout.database).is_err(),
        "a start took a replacement lock during removal"
    );
    drop(held);
    assert!(cli::lock_database(&layout.database).is_ok());
}

/// #117: a finished removal leaves its lock beside the removed directory, never inside it, and
/// every database command takes that same lock.
#[test]
#[cfg(unix)]
fn setup_delete_data_keeps_the_lock_outside_the_tree_and_shares_it() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("lockshare-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "history").unwrap();
        let outer = cli::outer_lock_for(&layout.database).unwrap().unwrap();
        assert!(
            outer.starts_with(layout.data_dir.parent().unwrap())
                && !outer.starts_with(&layout.data_dir)
        );

        // A hub started the usual way holds the outer lock, so removal is refused. (Created here
        // first: root never creates it, but opens one that exists.)
        drop(cli::try_lock_database_for_removal(&layout.database).unwrap());
        let hub = cli::lock_database(&layout.database).unwrap();
        assert_eq!(hub.outer(), Some(outer.as_path()));
        assert!(setup::uninstall(&host, &layout, &exe, true, &mut fake).is_err());
        assert!(layout.database.exists());
        drop(hub);

        let done = setup::uninstall(&host, &layout, &exe, true, &mut fake).unwrap();
        assert!(done.deleted_data && !layout.data_dir.exists());
        assert!(outer.exists(), "{os:?}: the lock must outlive the removal");
    }
}

/// #117: a database whose lock would have to live inside the removed tree (a nested database
/// directory) is refused rather than deleted under an unstable lock.
#[test]
#[cfg(unix)]
fn setup_delete_data_refuses_a_nested_database() {
    let home = scratch("nested");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    let nested = layout.data_dir.join("deeper/trackex.sqlite");
    std::fs::create_dir_all(nested.parent().unwrap()).unwrap();
    std::fs::write(&nested, "history").unwrap();
    let config = std::fs::read_to_string(&layout.config).unwrap();
    let config: String = config
        .lines()
        .map(|l| {
            if l.trim_start().starts_with("database") {
                format!("database = \"{}\"", nested.display())
            } else {
                l.to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    std::fs::write(&layout.config, config).unwrap();
    setup::uninstall(&host, &layout, &exe, false, &mut fake).unwrap();

    let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
        .unwrap_err()
        .to_string();
    assert!(error.contains("inside the data being deleted"), "{error}");
    assert!(nested.exists());
}

/// The config with its `key` line replaced by `line`, and `extra` at the end.
fn edit_config(layout: &Layout, key: &str, line: &str, extra: &str) {
    let config = std::fs::read_to_string(&layout.config).unwrap();
    let mut lines: Vec<&str> = config
        .lines()
        .map(|l| if l.starts_with(key) { line } else { l })
        .collect();
    lines.push(extra);
    std::fs::write(&layout.config, lines.join("\n")).unwrap();
}

/// F-090: data that `--delete-data` would leave behind (a database moved elsewhere) and a managed
/// hub's history, wherever its recovery roots are, are named and refused, each for its own reason,
/// before the service is stopped or anything deleted.
#[test]
fn setup_delete_data_refuses_data_kept_elsewhere() {
    for os in [Os::MacOs, Os::Linux] {
        for (managed, inside) in [(false, false), (true, false), (true, true)] {
            let home = scratch(&format!("elsewhere-{os:?}-{managed}-{inside}"));
            let host = host(os, &home);
            let layout = fixture_layout(&host);
            let exe = exe(&home);
            let mut fake = Fake::linux();
            setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
            let disk = home.join("other-disk");
            std::fs::create_dir_all(&disk).unwrap();
            let moved = disk.join("trackex.sqlite");
            std::fs::write(&moved, "history").unwrap();
            let named = if managed {
                let roots = if inside { &layout.data_dir } else { &disk };
                let extra = format!(
                    "[recovery]\nauthority = \"{0}/authority\"\njournal = \"{0}/journal\"\n\
                     deltas = \"{0}/deltas\"\n",
                    roots.display()
                );
                edit_config(&layout, "no such key", "", &extra);
                roots.join("deltas")
            } else {
                let line = format!("database = \"{}\"", moved.display());
                edit_config(&layout, "database", &line, "");
                moved.clone()
            };
            fake.take();

            let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
                .unwrap_err()
                .to_string();
            assert!(error.contains(&named.display().to_string()), "{error}");
            let managed_reason = error.contains("never deletes a recovery-managed history");
            assert_eq!(managed_reason, managed, "{error}");
            assert_eq!(
                error.contains("outside what it deletes"),
                !managed,
                "{error}"
            );
            assert!(fake.calls.is_empty(), "{:?}", fake.calls);
            assert!(moved.exists() && layout.config.exists() && layout.service_file.exists());
        }
    }
}

/// An older hub, started by hand, accepted a relative `database`. Even when that path resolves into
/// the data directory and a default database is there to lock as well, `--delete-data` refuses
/// before stopping or deleting anything, so the older hub keeps its live database.
#[test]
#[cfg(unix)]
fn setup_delete_data_refuses_a_relative_database_a_legacy_hub_holds() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("relative-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic default").unwrap();
        let legacy = layout.data_dir.join("legacy.sqlite");
        std::fs::write(&legacy, "synthetic legacy").unwrap();

        // Relative to this process's directory, which parallel tests share, so it is not changed.
        let mut relative: PathBuf = std::env::current_dir()
            .unwrap()
            .components()
            .map(|_| "..")
            .collect();
        relative.push(legacy.strip_prefix("/").unwrap());
        assert!(relative.is_relative());
        assert_eq!(
            relative.canonicalize().unwrap(),
            legacy.canonicalize().unwrap()
        );
        let line = format!("database = \"{}\"", relative.display());
        edit_config(&layout, "database", &line, "");
        let _held = cli::lock_database(&relative).unwrap();
        fake.take();

        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("is a relative path"), "{error}");
        assert!(fake.calls.is_empty(), "{:?}", fake.calls);
        assert!(legacy.exists(), "{os:?}: data deleted under a live hub");
        assert!(layout.database.exists() && layout.config.exists());
        assert!(layout.service_file.exists());
    }
}

/// A hub started before its config stopped loading still holds the database that config names, under
/// a name of its own beside the default one. `--delete-data` must lock that database too, and
/// delete nothing when the config is no TOML at all, so it names nothing that could be locked.
#[test]
fn setup_delete_data_keeps_a_live_database_a_broken_config_names() {
    for (tag, broken, reason) in [
        (
            "value",
            "bind = \"192.168.77.20\"",
            "is in use by a running hub",
        ),
        (
            "syntax",
            "bind = 192.168.77.20:18443",
            "cannot tell where the hub keeps its data",
        ),
    ] {
        for os in [Os::MacOs, Os::Linux] {
            let home = scratch(&format!("broken-config-{tag}-{os:?}"));
            let host = host(os, &home);
            let layout = fixture_layout(&host);
            let exe = exe(&home);
            let mut fake = Fake::linux();
            setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
            std::fs::write(&layout.database, "synthetic default").unwrap();
            let live = layout.data_dir.join("history.sqlite");
            std::fs::write(&live, "synthetic live").unwrap();
            let line = format!("database = \"{}\"", live.display());
            edit_config(&layout, "database", &line, "");
            hub::config::Config::load(&layout.config).unwrap();
            let _held = cli::lock_database(&live).unwrap();
            edit_config(&layout, "bind", broken, "");
            hub::config::Config::load(&layout.config).unwrap_err();

            let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
                .expect_err("the data of a live hub was deleted")
                .to_string();
            assert!(error.contains(reason), "{error}");
            assert!(live.exists() && layout.database.exists() && layout.config.exists());
        }
    }
}

/// A running hub keeps the database it started with when the config is pointed at another one, so
/// `--delete-data` refuses while any database in the data folder is held.
#[test]
fn setup_delete_data_keeps_a_live_database_the_config_no_longer_names() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("renamed-database-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        let live = layout.data_dir.join("history.sqlite");
        std::fs::write(&live, "synthetic live").unwrap();
        let held = cli::lock_database(&live).unwrap();
        let line = format!("database = \"{}\"", layout.database.display());
        edit_config(&layout, "database", &line, "");
        hub::config::Config::load(&layout.config).unwrap();

        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .expect_err("the data of a live hub was deleted")
            .to_string();
        assert!(error.contains("is in use by a running hub"), "{error}");
        assert!(live.exists() && layout.config.exists());

        // Once that hub has stopped, its lock file alone stops nothing.
        drop(held);
        setup::uninstall(&host, &layout, &exe, true, &mut fake).unwrap();
        assert!(!layout.data_dir.exists());
    }
}

/// TOML has more than one way to write the `[recovery]` table, and the config loads with each. None
/// lets `--delete-data` or `remove-data` delete a recovery-managed history.
#[test]
fn deleting_data_refuses_a_managed_history_however_its_config_spells_it() {
    for (tag, spelling) in [
        (
            "dotted",
            "recovery.authority = \"ROOT/a\"\nrecovery.journal = \"ROOT/j\"\nrecovery.deltas = \"ROOT/d\"",
        ),
        (
            "quoted",
            "[\"recovery\"]\nauthority = \"ROOT/a\"\njournal = \"ROOT/j\"\ndeltas = \"ROOT/d\"",
        ),
    ] {
        let home = scratch(&format!("managed-{tag}"));
        let host = host(Os::Linux, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic managed").unwrap();
        let roots = spelling.replace("ROOT", &home.join("recovery").display().to_string());
        edit_config(&layout, "no such key", "", &roots);
        let config = hub::config::Config::load(&layout.config).unwrap();
        assert!(config.recovery.is_some());

        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .expect_err("a managed history was deleted")
            .to_string();
        assert!(error.contains("recovery-managed history"), "{error}");
        let error = cli::run(&cli::Invocation {
            config: layout.config.clone(),
            command: Command::RemoveData,
        })
        .expect_err("a managed history was deleted")
        .to_string();
        assert!(error.contains("recovery-managed history"), "{error}");
        assert!(layout.database.exists() && layout.config.exists());
    }
}

/// F-068: `remove-data` (the Mac app's Delete Hub and Data) knows the files setup leaves in the data
/// folder: its lock on the config and the system unit of the sudo fallback.
#[test]
fn remove_data_takes_a_folder_setup_made() {
    for (os, failing) in [
        (Os::MacOs, vec![]),
        (Os::Linux, vec!["systemctl --user show-environment"]),
    ] {
        let home = scratch(&format!("remove-after-setup-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let mut fake = Fake {
            failing,
            ..Fake::linux()
        };
        setup::install(&host, &layout, &exe(&home), &options(), &mut fake).unwrap();
        assert!(layout.data_dir.join("config.toml.lock").exists());
        if os == Os::Linux {
            assert!(layout.data_dir.join("trackex-hub-tester.service").exists());
        }
        // In this process: a started program briefly shares the locks that parallel tests hold.
        cli::run(&cli::Invocation {
            config: layout.config.clone(),
            command: Command::RemoveData,
        })
        .unwrap();
        assert!(!layout.data_dir.exists());
    }
}

/// F-021: after the computer got another address, setup says so at once, with both addresses and the
/// keys to change, instead of waiting for a hub that cannot start.
#[test]
fn setup_names_a_listen_address_the_computer_no_longer_has() {
    let home = scratch("moved-address");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake::linux();
    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
    edit_config(&layout, "bind", "bind = \"192.168.77.9:18443\"", "");
    edit_config(
        &layout,
        "advertise_host",
        "advertise_host = \"192.168.77.9\"",
        "",
    );
    fake.take();
    let error = setup::install(&host, &layout, &exe, &options(), &mut fake)
        .unwrap_err()
        .to_string();
    for want in ["192.168.77.9", LAN, "`bind`", "`advertise_host`"] {
        assert!(error.contains(want), "{want}: {error}");
    }
    assert!(fake.calls.is_empty(), "{:?}", fake.calls);
}

/// #119: an installed user service takes precedence when this session cannot reach its manager,
/// whichever config home the first install used; no competing system unit is offered.
#[test]
fn setup_does_not_offer_a_second_service_when_the_user_manager_is_unreachable() {
    for xdg_second_session in [false, true] {
        let home = scratch(&format!("manager-gone-{xdg_second_session}"));
        let first = host(Os::Linux, &home);
        let layout = fixture_layout(&first);
        let exe = exe(&home);
        setup::install(&first, &layout, &exe, &options(), &mut Fake::linux()).unwrap();
        assert!(layout.service_file.exists());

        // The next session sees another XDG_CONFIG_HOME and cannot reach the manager.
        let mut second = host(Os::Linux, &home);
        if xdg_second_session {
            second.xdg_config_home = Some(home.join("elsewhere"));
        }
        let layout = fixture_layout(&second);
        let mut fake = Fake {
            failing: vec!["systemctl --user"],
            ..Fake::linux()
        };
        let error = setup::install(&second, &layout, &exe, &options(), &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("already runs the hub"), "{error}");
        assert!(error.contains("login session"), "{error}");
        assert!(
            !home.join("trackex-hub/trackex-hub-tester.service").exists()
                && !layout.data_dir.join("trackex-hub-tester.service").exists(),
            "a system unit was written beside an existing user service"
        );
    }
}

/// Review: `state/live-west/trackex.sqlite` and `state/live/west-trackex.sqlite` once shared one
/// outer lock name, so the second hub reported its database in use. Both are held at once now,
/// and each still excludes a second holder of the same database.
#[test]
fn two_databases_beside_each_other_hold_their_locks_at_once() {
    let home = scratch("lock-names");
    let one = home.join("state/live-west/trackex.sqlite");
    let two = home.join("state/live/west-trackex.sqlite");
    for db in [&one, &two] {
        std::fs::create_dir_all(db.parent().unwrap()).unwrap();
    }
    let first = cli::lock_database(&one).unwrap();
    let second = cli::lock_database(&two).unwrap();
    assert_ne!(first.outer(), second.outer());
    assert!(cli::lock_database(&one).is_err());
    assert!(cli::lock_database(&two).is_err());
    drop((first, second));
    assert!(cli::lock_database(&one).is_ok());
}

fn parse(args: &[&str]) -> Result<Command, String> {
    cli::parse(args.iter().map(OsString::from)).map(|i| i.command)
}

#[test]
fn setup_command_line() {
    assert_eq!(
        parse(&["setup"]),
        Ok(Command::Setup(SetupOptions::default()))
    );
    assert_eq!(
        parse(&["setup", "--port", "9443", "--advertise-host", "Hub.Local"]),
        Ok(Command::Setup(SetupOptions {
            port: Some(9443),
            advertise_host: Some("Hub.Local".to_owned()),
        }))
    );
    assert_eq!(
        parse(&["setup", "--uninstall"]),
        Ok(Command::Uninstall { delete_data: false })
    );
    assert_eq!(
        parse(&["setup", "--uninstall", "--delete-data"]),
        Ok(Command::Uninstall { delete_data: true })
    );
    for bad in [
        &["setup", "--delete-data"][..],
        &["setup", "--uninstall", "--port", "1"],
        &["setup", "--database", "/x"],
        &["setup", "--port", "0"],
        &["setup", "--qr"],
    ] {
        assert!(parse(bad).is_err(), "{bad:?} parsed");
    }
    assert!(cli::USAGE.contains("setup --uninstall [--delete-data]"));
}

#[test]
fn setup_linux_default_config_prefers_the_per_user_one() {
    let home = Path::new("/home/ann");
    let user = Path::new("/home/ann/.local/share/trackex-hub/config.toml");
    assert_eq!(
        cli::default_linux_config(Some(home), None, |p| p == user),
        user
    );
    assert_eq!(
        cli::default_linux_config(Some(home), None, |_| false),
        Path::new(cli::DEFAULT_CONFIG)
    );
    assert_eq!(
        cli::default_linux_config(None, None, |_| true),
        Path::new(cli::DEFAULT_CONFIG)
    );
    assert_eq!(
        cli::default_linux_config(Some(home), Some(Path::new("/x")), |p| p
            == Path::new("/x/trackex-hub/config.toml")),
        Path::new("/x/trackex-hub/config.toml")
    );
}

/// The readiness wait `setup` ends with, against a real `serve` on loopback: it waits out the
/// certificate's creation, pins it and sees `/readyz` answer 200; nothing listening times out on
/// the clock.
#[test]
#[cfg(unix)]
fn setup_waits_for_a_real_hub_to_be_ready() {
    use std::time::{Duration, Instant};

    let dir = scratch("ready");
    let data = dir.join("data");
    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let config_path = dir.join("config.toml");
    let bind: std::net::SocketAddr = format!("127.0.0.1:{port}").parse().unwrap();
    cli::init(
        &config_path,
        bind,
        "127.0.0.1",
        &data.join("trackex.sqlite"),
    )
    .unwrap();
    let config = hub::config::Config::load(&config_path).unwrap();

    let started = Instant::now();
    let error = setup::wait_ready(&config, Duration::from_secs(1))
        .unwrap_err()
        .to_string();
    assert!(error.contains("did not become ready within 1 s"), "{error}");
    assert!(started.elapsed() >= Duration::from_secs(1));

    let mut hub = std::process::Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
        .arg("--config")
        .arg(&config_path)
        .arg("serve")
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let ready = setup::wait_ready(&config, Duration::from_secs(60));
    hub.kill().unwrap();
    hub.wait().unwrap();
    ready.unwrap();
}

fn bind_of(layout: &Layout) -> SocketAddr {
    hub::config::Config::load(&layout.config).unwrap().bind
}

/// Setup never has the hub listen on all interfaces: a host name binds the detected private
/// address, loopback binds loopback, and without a private address it refuses with the fix.
#[test]
fn setup_never_listens_on_all_interfaces() {
    for (advertised, want) in [
        ("hub.local", "192.168.77.20:18443"),
        ("192.168.77.20", "192.168.77.20:18443"),
        ("127.0.0.1", "127.0.0.1:18443"),
        ("localhost", "127.0.0.1:18443"),
    ] {
        let home = scratch(&format!("bind-{advertised}"));
        let host = host(Os::MacOs, &home);
        let layout = fixture_layout(&host);
        let options = SetupOptions {
            port: Some(18443),
            advertise_host: Some(advertised.to_owned()),
        };
        setup::install(&host, &layout, &exe(&home), &options, &mut Fake::default()).unwrap();
        let bind = bind_of(&layout);
        assert!(!bind.ip().is_unspecified(), "{advertised}: {bind}");
        assert_eq!(bind.to_string(), want, "{advertised}");
    }

    // A public address (a router's) the computer does not hold: never a wildcard; the config
    // check refuses a listener that cannot serve it, before anything is written.
    let home = scratch("bind-public");
    let public = host(Os::MacOs, &home);
    let layout = fixture_layout(&public);
    let options = SetupOptions {
        port: Some(18443),
        advertise_host: Some("203.0.113.5".to_owned()),
    };
    assert!(
        setup::install(
            &public,
            &layout,
            &exe(&home),
            &options,
            &mut Fake::default()
        )
        .is_err()
    );
    assert!(!layout.config.exists());

    // No private address: refused before anything is written or started.
    let home = scratch("bind-none");
    let host = host(Os::MacOs, &home);
    let layout = fixture_layout(&host);
    let mut fake = Fake {
        no_lan: true,
        ..Fake::default()
    };
    let options = SetupOptions {
        port: None,
        advertise_host: Some("hub.local".to_owned()),
    };
    let error = setup::install(&host, &layout, &exe(&home), &options, &mut fake)
        .unwrap_err()
        .to_string();
    assert!(error.contains("--advertise-host 192.168.1.20"), "{error}");
    assert!(error.contains("--advertise-host 127.0.0.1"), "{error}");
    assert!(!layout.config.exists());
    assert!(fake.calls.is_empty(), "{:?}", fake.calls);
    assert!(setup::setup_bind("hub.local", 1, &fake).is_err());
    // The loopback name with a final dot is still loopback, as config loading reads it.
    for name in ["localhost.", "LOCALHOST."] {
        let bind = setup::setup_bind(name, 1, &fake).unwrap();
        assert_eq!(bind.to_string(), "127.0.0.1:1", "{name}");
    }
    assert!(setup::setup_bind("localhost..", 1, &fake).is_err());
}

/// Set in the child process that runs the umask case: the file it writes its result to.
#[cfg(unix)]
const UMASK_RESULT: &str = "TRACKEX_TEST_UMASK_RESULT";
#[cfg(unix)]
const UMASK_START: &str = "TRACKEX_TEST_UMASK";

/// The mode a new file gets now: it shows this process's umask without changing it.
#[cfg(unix)]
fn new_file_mode(dir: &Path, name: &str) -> u32 {
    let file = dir.join(name);
    std::fs::File::create(&file).unwrap();
    mode(&file)
}

/// Service files and the config are 0600 and the directories setup creates 0700, whatever the
/// umask. The umask belongs to the whole process, so each case runs in a process of its own.
#[test]
#[cfg(unix)]
fn setup_writes_private_files_whatever_the_umask() {
    if let Some(result) = std::env::var_os(UMASK_RESULT) {
        let mask: libc::mode_t = std::env::var(UMASK_START).unwrap().parse().unwrap();
        // SAFETY: umask has no preconditions, and this child process runs only this test.
        unsafe { libc::umask(mask) };
        check_private_files();
        std::fs::write(result, "private").unwrap();
        return;
    }
    let dir = scratch("umask-parent");
    let before = new_file_mode(&dir, "before");
    let children: Vec<_> = [0o000, 0o022, 0o077]
        .into_iter()
        .map(|mask: u32| {
            let result = dir.join(format!("result-{mask}"));
            let child = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "setup_writes_private_files_whatever_the_umask"])
                .env(UMASK_RESULT, &result)
                .env(UMASK_START, mask.to_string())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .unwrap();
            (mask, result, child)
        })
        .collect();
    for (mask, result, child) in children {
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success(), "umask {mask:o}: {output:?}");
        // A filter that matched nothing would succeed too.
        assert_eq!(std::fs::read_to_string(result).unwrap(), "private");
    }
    assert_eq!(new_file_mode(&dir, "after"), before);
}

#[cfg(unix)]
fn check_private_files() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("umask-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        setup::install(&host, &layout, &exe(&home), &options(), &mut Fake::linux()).unwrap();
        assert_eq!(mode(&layout.service_file), 0o600, "{os:?} service file");
        assert_eq!(mode(&layout.config), 0o600, "{os:?} config");
        assert_eq!(
            mode(layout.service_file.parent().unwrap()),
            0o700,
            "{os:?} service directory"
        );
        if os == Os::Linux {
            assert_eq!(mode(&home.join(".config")), 0o700);
            // The sudo fallback's unit too (a fresh install: an existing user unit refuses it).
            let home = scratch("umask-fallback");
            let fresh = self::host(os, &home);
            let layout = fixture_layout(&fresh);
            let mut fake = Fake {
                failing: vec!["systemctl --user"],
                ..Fake::linux()
            };
            let Installed::NeedsSudo { unit, .. } =
                setup::install(&fresh, &layout, &exe(&home), &options(), &mut fake).unwrap()
            else {
                panic!("expected NeedsSudo");
            };
            assert_eq!(mode(&unit), 0o600);
        }
    }
}

#[test]
fn setup_retries_a_service_update_after_manager_failure() {
    for (os, failed_command, retry_action) in [
        (
            Os::MacOs,
            "/bin/launchctl bootout",
            "/bin/launchctl bootstrap",
        ),
        (
            Os::Linux,
            "systemctl --user daemon-reload",
            "systemctl --user restart",
        ),
    ] {
        let home = scratch(&format!("retry-update-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        let install = |fake: &mut Fake| setup::install(&host, &layout, &exe, &options(), fake);
        install(&mut fake).unwrap();
        {
            let _other_setup = cli::lock_file(&layout.config).unwrap();
            assert!(install(&mut fake).is_err(), "{os:?}");
        }
        std::fs::write(&exe, b"updated hub binary").unwrap();
        fake.failing.push(failed_command);
        let error = install(&mut fake).unwrap_err().to_string();
        assert!(error.contains(failed_command), "{os:?}: {error}");
        fake.failing.clear();
        fake.take();
        let restarts = |fake: &mut Fake| {
            fake.take()
                .iter()
                .filter(|call| call.starts_with(retry_action))
                .count()
        };
        assert_eq!(
            install(&mut fake).unwrap(),
            Installed::Service { changed: true },
            "{os:?}"
        );
        assert_eq!(restarts(&mut fake), 1, "{os:?}: recovery restart");
        assert_eq!(
            install(&mut fake).unwrap(),
            Installed::Service { changed: false },
            "{os:?}"
        );
        assert_eq!(restarts(&mut fake), 0, "{os:?}: restarted again");
    }
}

/// A rerun after `pipx upgrade` (a new binary at the same path) or an edited port restarts the
/// running hub, on both platforms.
#[test]
fn setup_rerun_restarts_after_an_upgrade_or_a_port_change() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("upgrade-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        let unchanged = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        assert_eq!(unchanged, Installed::Service { changed: false }, "{os:?}");
        fake.take();

        let restarted = |fake: &mut Fake| {
            let calls = fake.take();
            match os {
                Os::MacOs => {
                    calls.contains(&format!("/bin/launchctl bootout gui/501/{LAUNCHD_LABEL}"))
                        && calls
                            .iter()
                            .any(|c| c.starts_with("/bin/launchctl bootstrap"))
                }
                Os::Linux => calls.contains(&format!("systemctl --user restart {SYSTEMD_UNIT}")),
            }
        };
        // pipx upgrade: the same path, a new binary.
        std::fs::write(&exe, "#!/bin/sh\n# 1.0.1\n").unwrap();
        let upgraded = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        assert_eq!(upgraded, Installed::Service { changed: true }, "{os:?}");
        assert!(restarted(&mut fake), "{os:?}: upgrade did not restart");

        // The port edited in the config, as the guide says.
        let config = std::fs::read_to_string(&layout.config).unwrap();
        std::fs::write(&layout.config, config.replace(":18443", ":18444")).unwrap();
        let moved = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        assert_eq!(moved, Installed::Service { changed: true }, "{os:?}");
        assert!(restarted(&mut fake), "{os:?}: port change did not restart");
    }
}

/// After the sudo fallback, a rerun never installs a competing user unit, and an upgrade gives
/// the one sudo command that updates the system unit and restarts the hub.
#[test]
#[cfg(unix)]
fn setup_sudo_fallback_rerun_gives_the_restart_command() {
    let home = scratch("sudo-rerun");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    let exe = exe(&home);
    let mut fake = Fake {
        failing: vec!["systemctl --user"],
        ..Fake::linux()
    };
    let Installed::NeedsSudo { unit, command } =
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap()
    else {
        panic!("expected NeedsSudo");
    };
    assert!(
        command.contains("systemctl restart trackex-hub-tester.service"),
        "{command}"
    );
    // The person runs the sudo command.
    std::fs::create_dir_all(&layout.system_unit_dir).unwrap();
    let installed = layout.system_unit_dir.join("trackex-hub-tester.service");
    assert!(run_sudo_command(&command, ""));
    assert_eq!(
        std::fs::read(&unit).unwrap(),
        std::fs::read(&installed).unwrap()
    );
    assert_eq!(
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap(),
        Installed::SystemService
    );

    // pipx upgrade, now from a session that reaches the user manager.
    std::fs::write(&exe, "#!/bin/sh\n# 1.0.1\n").unwrap();
    fake.failing.clear();
    fake.take();
    let Installed::SystemServiceOutdated { unit, command } =
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap()
    else {
        panic!("expected SystemServiceOutdated");
    };
    assert!(command.starts_with("sudo sh -c '"), "{command}");
    assert!(command.contains(&unit.display().to_string()), "{command}");
    assert!(
        command.contains("systemctl restart trackex-hub-tester.service"),
        "{command}"
    );
    assert_ne!(
        std::fs::read_to_string(&unit).unwrap(),
        std::fs::read_to_string(&installed).unwrap()
    );
    assert!(
        !layout.service_file.exists(),
        "a competing user unit was installed"
    );
    assert!(
        !fake.calls.iter().any(|c| c.starts_with("systemctl --user")),
        "{:?}",
        fake.calls
    );
}

/// What `setup` writes for `installed`: standard output, then the progress, and whether the person
/// has to act.
fn outcome(installed: &Installed) -> (String, String, bool) {
    let (mut requested, mut progress) = (Vec::new(), Vec::new());
    let act = setup::output::write_outcome(installed, &mut requested, &mut progress).unwrap();
    (
        String::from_utf8(requested).unwrap(),
        String::from_utf8(progress).unwrap(),
        act,
    )
}

/// The progress names no account, unit or path; a needed command is alone on standard output.
#[test]
fn setup_messages_repeat_no_account_detail_and_give_the_command() {
    // A name and paths that no fixed prose holds by chance.
    let unit = PathBuf::from("/synthetic-home/zq-account/trackex-hub-zq-account.service");
    let command = setup::system_unit_command(
        &unit,
        "trackex-hub-zq-account.service",
        Path::new("/synthetic-units"),
        Path::new("/synthetic-home/zq-account/pending"),
    );
    let needing_action = [
        Installed::NeedsSudo {
            unit: unit.clone(),
            command: command.clone(),
        },
        Installed::SystemServiceOutdated {
            unit,
            command: command.clone(),
        },
    ];
    let ready = [
        Installed::SystemService,
        Installed::Service { changed: true },
        Installed::Service { changed: false },
    ];
    let private = |progress: &str| {
        for detail in ["zq-account", "synthetic-", ".service", "sudo "] {
            assert!(!progress.contains(detail), "{detail:?} in {progress}");
        }
    };
    for installed in &needing_action {
        let (requested, progress, act) = outcome(installed);
        assert!(act);
        assert_eq!(requested, format!("{command}\n"));
        private(&progress);
        assert!(progress.contains("this one command"), "{progress}");
        assert!(progress.contains("trackex-hub setup again"), "{progress}");
    }
    for installed in &ready {
        let (requested, progress, act) = outcome(installed);
        assert!(!act);
        assert_eq!(requested, "");
        private(&progress);
        assert!(progress.contains("hub"), "{progress}");
    }
}

/// A command that cannot be written fails `setup`, and the error does not carry it elsewhere.
#[test]
fn setup_reports_an_unwritten_command_without_repeating_it() {
    struct Closed;
    impl std::io::Write for Closed {
        fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
            Err(std::io::ErrorKind::BrokenPipe.into())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let installed = Installed::NeedsSudo {
        unit: PathBuf::from("/synthetic-home/unit"),
        command: "sudo synthetic-command zq-account".to_owned(),
    };
    let error = setup::output::write_outcome(&installed, &mut Closed, &mut Vec::new())
        .unwrap_err()
        .to_string();
    assert!(error.contains("standard output"), "{error}");
    assert!(!error.contains("zq-account"), "{error}");
    assert!(!error.contains("synthetic"), "{error}");
}

/// The unit name holds the user's name, which the shell must read as it is: one word, nothing run.
#[test]
#[cfg(unix)]
fn setup_sudo_command_quotes_an_unusual_user_name() {
    let home = scratch("odd-user");
    let name = setup::system_unit_name("o'dd $(false) name");
    let unit = home.join(&name);
    std::fs::write(&unit, "synthetic unit\n").unwrap();
    let units = home.join("units");
    std::fs::create_dir(&units).unwrap();
    let pending = home.join("pending");
    std::fs::write(&pending, "").unwrap();
    let command = setup::system_unit_command(&unit, &name, &units, &pending);
    // The stand-in `systemctl` records its last argument for each step.
    let seen = home.join("seen");
    let script = format!(
        "sudo() {{ shift 2; eval \"$1\"; }}\n\
         install() {{ cp \"$7\" \"$8\"; }}\n\
         systemctl() {{ for last; do :; done; printf '%s\\n' \"$last\" >>\"$SEEN\"; }}\n\
         {command}\n"
    );
    let status = std::process::Command::new("/bin/sh")
        .args(["-c", &script])
        .env("SEEN", &seen)
        .status()
        .unwrap();
    assert!(status.success(), "{command}");
    assert_eq!(
        std::fs::read_to_string(&seen).unwrap(),
        format!("daemon-reload\n{name}\n{name}\n")
    );
    assert!(units.join(&name).exists());
    assert!(!pending.exists());
}

/// Uninstall keeps the one-owner rule: a service the Mac app (or another copy) runs is left alone.
#[test]
fn setup_uninstall_leaves_another_copys_service_alone() {
    let home = scratch("uninstall-owner");
    let host = host(Os::MacOs, &home);
    let layout = fixture_layout(&host);
    let app = home.join("Applications/Trackex Hub.app/Contents/MacOS/trackex-hub");
    std::fs::create_dir_all(app.parent().unwrap()).unwrap();
    std::fs::write(&app, "").unwrap();
    std::fs::create_dir_all(layout.service_file.parent().unwrap()).unwrap();
    std::fs::write(
        &layout.service_file,
        setup::launch_agent_plist(&app, &layout),
    )
    .unwrap();
    std::fs::create_dir_all(&layout.data_dir).unwrap();
    std::fs::write(&layout.database, "history").unwrap();

    for delete_data in [false, true] {
        let mut fake = Fake::default();
        let error = setup::uninstall(&host, &layout, &exe(&home), delete_data, &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("Trackex Hub app"), "{error}");
        assert!(fake.calls.is_empty(), "{:?}", fake.calls);
        assert!(layout.service_file.exists() && layout.database.exists());
    }
}

/// A probe that fails is unknown, never stopped: nothing is removed. Linux without the user
/// manager, or with a failed disable, keeps the unit file even when the data is kept.
#[test]
fn setup_uninstall_refuses_when_the_stop_is_unconfirmed() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("unknown-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic history").unwrap();
        let before = kept(&layout);

        let cases: &[&[&'static str]] = match os {
            Os::MacOs => &[&["/bin/launchctl print"]],
            Os::Linux => &[
                &["systemctl --user is-active"],
                &["systemctl --user"],
                &["systemctl --user disable"],
            ],
        };
        for failing in cases {
            for delete_data in [false, true] {
                fake.failing = failing.to_vec();
                let error = setup::uninstall(&host, &layout, &exe, delete_data, &mut fake)
                    .unwrap_err()
                    .to_string();
                assert!(
                    error.contains("nothing was removed"),
                    "{os:?} {failing:?}: {error}"
                );
                assert!(layout.service_file.exists(), "{os:?} {failing:?}");
                assert_eq!(
                    kept(&layout),
                    before,
                    "{os:?} {failing:?} delete_data={delete_data}"
                );
                fake.failing.clear();
                // Back to a running unit for the next case.
                fake.unit_stopped = false;
                fake.unloaded = false;
            }
        }
    }
}

/// `--delete-data` takes the hub's own database lock (before deleting anything): a hub holding it (a foreground
/// `serve`, another service manager) stops the delete, with no service of this user installed.
#[test]
fn setup_delete_data_refuses_while_a_hub_holds_the_database() {
    for os in [Os::MacOs, Os::Linux] {
        let home = scratch(&format!("held-{os:?}"));
        let host = host(os, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic history").unwrap();
        let before = kept(&layout);
        // The service is removed first; then a hub is started in a terminal on the same data.
        setup::uninstall(&host, &layout, &exe, false, &mut fake).unwrap();
        let held = cli::lock_database(&layout.database).unwrap();

        let error = setup::uninstall(&host, &layout, &exe, true, &mut fake)
            .unwrap_err()
            .to_string();
        assert!(error.contains("in use by a running hub"), "{error}");
        assert!(error.contains("not deleted"), "{error}");
        assert_eq!(
            kept(&layout),
            before,
            "{os:?}: data changed under a live hub"
        );

        drop(held);
        let done = setup::uninstall(&host, &layout, &exe, true, &mut fake).unwrap();
        assert!(done.deleted_data && !layout.data_dir.exists());
    }
}

/// Setup turns lingering off again on uninstall when it turned it on, and only then.
#[test]
fn setup_uninstall_restores_lingering() {
    for (initially, want_disable) in [("Linger=no\n", true), ("Linger=yes\n", false)] {
        let home = scratch(&format!("linger-{want_disable}"));
        let host = host(Os::Linux, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        fake.stdout = vec![("loginctl show-user", initially)];
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        fake.take();
        setup::uninstall(&host, &layout, &exe, false, &mut fake).unwrap();
        let calls = fake.take();
        assert_eq!(
            calls.contains(&"loginctl disable-linger tester".to_owned()),
            want_disable,
            "{calls:?}"
        );
        assert!(!layout.data_dir.join(setup::LINGER_MARKER).exists());
    }
}

/// A peer that keeps trickling bytes cannot hold the readiness read past its deadline.
#[test]
fn setup_readiness_read_ends_at_the_deadline() {
    use std::io::Write;
    use std::time::{Duration, Instant};

    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    std::thread::spawn(move || {
        let Ok((mut peer, _)) = listener.accept() else {
            return;
        };
        // A TLS handshake record header announcing 16 KiB, then one byte at a time, each well
        // inside any per-read timeout.
        if peer.write_all(&[0x16, 0x03, 0x03, 0x40, 0x00]).is_err() {
            return;
        }
        while peer.write_all(&[0]).is_ok() {
            std::thread::sleep(Duration::from_millis(200));
        }
    });
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let started = Instant::now();
        let pin = "0".repeat(64);
        let result = setup::readyz_status(addr, &pin, Instant::now() + Duration::from_secs(2));
        let _ = tx.send((result.is_err(), started.elapsed()));
    });
    let (failed, took) = rx
        .recv_timeout(Duration::from_secs(20))
        .expect("the readiness read outlived its deadline");
    assert!(failed);
    assert!(took < Duration::from_secs(4), "{took:?}");
}

/// A sudo command that stopped part way (after the copy, the reload or the enable) leaves the unit
/// file current while the old process may still run, so setup keeps asking for the command until a
/// restart has succeeded, on a first install and on an upgrade.
#[test]
#[cfg(unix)]
fn setup_sudo_fallback_asks_until_the_restart_succeeds() {
    for failing in ["daemon-reload", "enable", "restart"] {
        // The quote and space check the command's quoting of the marker's path.
        let home = scratch(&format!("unfinished o'{failing} x"));
        let host = host(Os::Linux, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake {
            failing: vec!["systemctl --user"],
            ..Fake::linux()
        };
        std::fs::create_dir_all(&layout.system_unit_dir).unwrap();
        let installed = layout.system_unit_dir.join("trackex-hub-tester.service");
        let Installed::NeedsSudo { unit, mut command } =
            setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap()
        else {
            panic!("expected NeedsSudo");
        };
        for version in ["first install", "upgrade"] {
            if version == "upgrade" {
                std::fs::write(&exe, "#!/bin/sh\n# 1.0.1\n").unwrap();
                let Installed::SystemServiceOutdated { command: next, .. } =
                    setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap()
                else {
                    panic!("{failing}: expected SystemServiceOutdated");
                };
                command = next;
            }
            assert!(!run_sudo_command(&command, failing), "{failing} {version}");
            assert_eq!(
                std::fs::read(&unit).unwrap(),
                std::fs::read(&installed).unwrap()
            );
            // Twice: asking again must not forget that the restart is still owed.
            for _ in 0..2 {
                let again = setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
                let Installed::SystemServiceOutdated { command: next, .. } = again else {
                    panic!("{failing} {version}: reported {again:?}");
                };
                command = next;
            }
            assert!(run_sudo_command(&command, ""), "{failing} {version}");
            assert_eq!(
                setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap(),
                Installed::SystemService,
                "{failing} {version}"
            );
        }
    }
}

/// A failed, empty or unrecognised lingering query does not show that lingering was off, so
/// uninstall must not turn it off.
#[test]
fn setup_leaves_lingering_it_could_not_confirm_was_off() {
    for (tag, answer, failing) in [
        ("failed", "Linger=no\n", vec!["loginctl show-user"]),
        ("empty", "", vec![]),
        ("unknown", "Linger=maybe\n", vec![]),
    ] {
        let home = scratch(&format!("linger-{tag}"));
        let host = host(Os::Linux, &home);
        let layout = fixture_layout(&host);
        let exe = exe(&home);
        let mut fake = Fake {
            stdout: vec![("loginctl show-user", answer)],
            failing,
            ..Fake::linux()
        };
        setup::install(&host, &layout, &exe, &options(), &mut fake).unwrap();
        assert!(
            !layout.data_dir.join(setup::LINGER_MARKER).exists(),
            "{tag}"
        );
        fake.take();
        setup::uninstall(&host, &layout, &exe, false, &mut fake).unwrap();
        let calls = fake.take();
        assert!(
            !calls
                .iter()
                .any(|c| c.starts_with("loginctl disable-linger")),
            "{tag}: {calls:?}"
        );
    }
}

/// A unit installed at the default location is neither reported absent nor guessed at when this
/// session has another `XDG_CONFIG_HOME`, also when it is stopped but enabled.
#[test]
#[cfg(unix)]
fn setup_uninstall_refuses_a_default_unit_under_another_config_home() {
    for second_unit in [false, true] {
        let home = scratch(&format!("changed-config-{second_unit}"));
        let first = host(Os::Linux, &home);
        let layout = fixture_layout(&first);
        let exe = exe(&home);
        let mut fake = Fake::linux();
        setup::install(&first, &layout, &exe, &options(), &mut fake).unwrap();
        std::fs::write(&layout.database, "synthetic history").unwrap();
        let wants = layout
            .service_file
            .with_file_name("default.target.wants")
            .join(SYSTEMD_UNIT);
        std::fs::create_dir_all(wants.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink(&layout.service_file, &wants).unwrap();
        let before = kept(&layout);

        let mut changed = first.clone();
        changed.xdg_config_home = Some(home.join("other/config"));
        let changed_layout = fixture_layout(&changed);
        if second_unit {
            std::fs::create_dir_all(changed_layout.service_file.parent().unwrap()).unwrap();
            std::fs::copy(&layout.service_file, &changed_layout.service_file).unwrap();
        }
        fake.unit_stopped = true;
        fake.take();
        for delete_data in [false, true] {
            let error = setup::uninstall(&changed, &changed_layout, &exe, delete_data, &mut fake)
                .unwrap_err()
                .to_string();
            assert!(
                error.contains(&layout.service_file.display().to_string()),
                "{error}"
            );
            assert!(error.contains("nothing was removed"), "{error}");
            assert!(fake.calls.is_empty(), "{:?}", fake.calls);
            assert!(layout.service_file.exists() && wants.exists());
            assert_eq!(kept(&layout), before);
        }

        // Naming the default config home is not a change, and removes the unit.
        let mut same = first.clone();
        same.xdg_config_home = Some(home.join(".config"));
        let done = setup::uninstall(&same, &fixture_layout(&same), &exe, false, &mut fake).unwrap();
        assert!(done.removed_service);
        assert!(!layout.service_file.exists());
    }
}

/// An installed system unit elsewhere (as the computer's own would be) is not what a fixture sees.
#[test]
fn setup_fixtures_keep_to_their_own_system_unit_directory() {
    let home = scratch("own-units");
    let elsewhere = scratch("own-units-host");
    let host = host(Os::Linux, &home);
    let layout = fixture_layout(&host);
    assert!(layout.system_unit_dir.starts_with(&home));
    let outside = elsewhere.join(setup::system_unit_name(&host.user));
    std::fs::write(&outside, "synthetic installed unit").unwrap();
    let installed =
        setup::install(&host, &layout, &exe(&home), &options(), &mut Fake::linux()).unwrap();
    assert_eq!(installed, Installed::Service { changed: true });
}

#[test]
fn setup_scratch_directories_are_removed() {
    let dir = scratch("cleanup");
    let path = dir.to_path_buf();
    std::fs::create_dir_all(path.join("a/b")).unwrap();
    std::fs::write(path.join("a/b/file"), "x").unwrap();
    drop(dir);
    assert!(!path.exists());
}
