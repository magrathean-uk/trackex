//! How often an install fingerprints the binary and the config.

use super::*;

/// A computer whose commands all succeed, apart from the user manager when it is unreachable.
struct Manager {
    reachable: bool,
}

impl System for Manager {
    fn run(&mut self, _program: &str, args: &[&str]) -> std::io::Result<Ran> {
        let success = self.reachable || !args.contains(&"show-environment");
        Ok(Ran {
            success,
            code: Some(i32::from(!success)),
            stdout: "Linger=yes\n".to_owned(),
            stderr: String::new(),
        })
    }

    fn systemd_running(&self) -> bool {
        true
    }

    fn is_local_address(&self, _ip: IpAddr) -> bool {
        true
    }
}

/// A scratch home with a synthetic binary; system units stay inside it.
struct Fixture {
    host: Host,
    layout: Layout,
    exe: PathBuf,
}

impl Fixture {
    fn new(tag: &str) -> Self {
        let home =
            std::env::temp_dir().join(format!("trackex-fingerprint-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        let home = home.canonicalize().unwrap();
        let exe = home.join("trackex-hub");
        std::fs::write(&exe, "#!/bin/sh\n").unwrap();
        let host = Host {
            os: Os::Linux,
            home,
            xdg_data_home: None,
            xdg_config_home: None,
            uid: 501,
            user: "tester".to_owned(),
        };
        let mut layout = Layout::for_host(&host);
        layout.system_unit_dir = host.home.join("etc-systemd-system");
        Self { host, layout, exe }
    }

    /// Installs, and returns what was done with the number of files fingerprinted.
    fn install(&self, reachable: bool) -> (Installed, usize) {
        let options = SetupOptions {
            port: Some(18443),
            advertise_host: Some("192.168.77.20".to_owned()),
        };
        FINGERPRINTS.set(0);
        let installed = install(
            &self.host,
            &self.layout,
            &self.exe,
            &options,
            &mut Manager { reachable },
        )
        .unwrap();
        (installed, FINGERPRINTS.get())
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.host.home);
    }
}

#[test]
fn a_user_install_builds_only_the_user_definition() {
    let fixture = Fixture::new("user");
    let (installed, fingerprints) = fixture.install(true);
    assert_eq!(installed, Installed::Service { changed: true });
    // The binary and the config, once.
    assert_eq!(fingerprints, 2);
    assert_eq!(
        std::fs::read_to_string(&fixture.layout.service_file).unwrap(),
        systemd_unit(&fixture.exe, &fixture.layout, None)
    );
}

#[test]
fn the_system_fallback_and_its_upgrade_build_one_definition() {
    let fixture = Fixture::new("fallback");
    let (installed, fingerprints) = fixture.install(false);
    let Installed::NeedsSudo { unit, .. } = installed else {
        panic!("{installed:?}");
    };
    assert_eq!(fingerprints, 2);
    let definition = || systemd_unit(&fixture.exe, &fixture.layout, Some("tester"));
    assert_eq!(std::fs::read_to_string(&unit).unwrap(), definition());

    // As the sudo command leaves it.
    std::fs::create_dir_all(&fixture.layout.system_unit_dir).unwrap();
    let installed_unit = fixture
        .layout
        .system_unit_dir
        .join(system_unit_name("tester"));
    std::fs::copy(&unit, installed_unit).unwrap();
    std::fs::remove_file(fixture.layout.data_dir.join(SERVICE_UPDATE_PENDING)).unwrap();
    assert_eq!(fixture.install(true), (Installed::SystemService, 2));

    std::fs::write(&fixture.exe, "#!/bin/sh\n# upgraded\n").unwrap();
    let (upgraded, fingerprints) = fixture.install(true);
    assert!(
        matches!(upgraded, Installed::SystemServiceOutdated { .. }),
        "{upgraded:?}"
    );
    assert_eq!(fingerprints, 2);
    assert_eq!(std::fs::read_to_string(&unit).unwrap(), definition());
}
