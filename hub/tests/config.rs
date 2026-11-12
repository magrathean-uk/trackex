use std::net::{IpAddr, SocketAddr};

use hub::config::{Config, ConfigError};

#[test]
fn accepts_loopback_and_private_bind_addresses() {
    for bind in [
        "127.0.0.1:8443",
        "10.8.0.1:8443",
        "172.16.5.4:8443",
        "192.168.1.2:8443",
        "100.64.0.1:8443",
        "[::1]:8443",
        "[fd00::1]:8443",
        "[::ffff:10.0.0.1]:8443",
    ] {
        let config = Config::from_toml(&format!("bind = \"{bind}\""))
            .unwrap_or_else(|e| panic!("{bind} refused: {e}"));
        assert_eq!(config.bind, bind.parse::<SocketAddr>().unwrap());
    }
}

#[test]
fn refuses_unknown_key() {
    let err = Config::from_toml("bind = \"10.8.0.1:8443\"\nport = 9000\n").unwrap_err();
    assert!(matches!(err, ConfigError::Parse(_)), "{err:?}");
    assert!(err.to_string().contains("unknown field `port`"), "{err}");
}

#[test]
fn refuses_missing_bind() {
    let err = Config::from_toml("").unwrap_err();
    assert!(matches!(err, ConfigError::Parse(_)), "{err:?}");
}

#[test]
fn refuses_public_bind_addresses() {
    for bind in [
        "0.0.0.0:8443",
        "8.8.8.8:8443",
        "203.0.113.7:8443",
        "169.254.1.1:8443",
        "255.255.255.255:8443",
        "[::]:8443",
        "[2001:db8::1]:8443",
        "[2a01:4f8::1]:8443",
        "[fe80::1]:8443",
        "[::ffff:8.8.8.8]:8443",
    ] {
        let err = Config::from_toml(&format!("bind = \"{bind}\"")).unwrap_err();
        let expected: IpAddr = bind.parse::<SocketAddr>().unwrap().ip();
        assert!(
            matches!(err, ConfigError::PublicBind(ip) if ip == expected),
            "{bind}: {err:?}"
        );
    }
}

#[test]
fn load_reads_a_file_and_reports_a_missing_one() {
    let dir = std::env::temp_dir().join(format!("trackex-hub-config-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("hub.toml");
    std::fs::write(&path, "bind = \"127.0.0.1:0\"\n").unwrap();
    assert_eq!(
        Config::load(&path).unwrap().bind,
        "127.0.0.1:0".parse::<SocketAddr>().unwrap()
    );
    std::fs::remove_file(&path).unwrap();
    assert!(matches!(Config::load(&path), Err(ConfigError::Io(_))));
    std::fs::remove_dir(&dir).unwrap();
}
