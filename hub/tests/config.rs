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

/// F-214: a relative database would be another file in every directory a command starts in.
#[test]
fn refuses_a_relative_database() {
    let err =
        Config::from_toml("bind = \"10.8.0.1:8443\"\ndatabase = \"trackex.sqlite\"\n").unwrap_err();
    assert!(matches!(err, ConfigError::RelativeDatabase(_)), "{err:?}");
}

#[test]
fn load_reads_a_file_and_reports_a_missing_one() {
    let dir = std::env::temp_dir().join(format!("trackex-hub-config-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("hub.toml");
    std::fs::write(&path, "bind = \"127.0.0.1:8443\"\n").unwrap();
    assert_eq!(
        Config::load(&path).unwrap().bind,
        "127.0.0.1:8443".parse::<SocketAddr>().unwrap()
    );
    std::fs::remove_file(&path).unwrap();
    assert!(matches!(Config::load(&path), Err(ConfigError::Io(_))));
    std::fs::remove_dir(&dir).unwrap();
}

#[test]
fn the_private_network_shape_parses_unchanged() {
    let config = Config::from_toml(
        "bind = \"10.8.0.1:8443\"\ndatabase = \"/var/lib/trackex-hub/trackex.sqlite\"\n",
    )
    .unwrap();
    assert!(!config.lan);
    assert!(!config.filters_peers());
    assert!(!config.backup_before_upgrade);
    assert_eq!(config.advertise_host, None);
    assert_eq!(config.hub_url(), "https://10.8.0.1:8443");
    assert_eq!(config.certificate_names(), vec!["10.8.0.1".to_owned()]);
}

#[test]
fn recovery_roots_are_explicit_and_absolute() {
    let config = Config::from_toml(
        "bind = \"127.0.0.1:8443\"\n[recovery]\nauthority = \"/srv/recovery/authority\"\njournal = \"/srv/recovery/journal\"\ndeltas = \"/srv/backup/deltas\"\n",
    )
    .unwrap();
    let recovery = config.recovery.unwrap();
    assert_eq!(
        recovery.authority,
        std::path::PathBuf::from("/srv/recovery/authority")
    );
    assert_eq!(
        recovery.journal,
        std::path::PathBuf::from("/srv/recovery/journal")
    );
    assert_eq!(
        recovery.deltas,
        std::path::PathBuf::from("/srv/backup/deltas")
    );
    let relative = Config::from_toml(
        "bind = \"127.0.0.1:8443\"\n[recovery]\nauthority = \"authority\"\njournal = \"/srv/recovery/journal\"\ndeltas = \"/srv/backup/deltas\"\n",
    )
    .unwrap_err();
    assert!(matches!(relative, ConfigError::InvalidRecoveryRoots));
    let nested = Config::from_toml(
        "bind = \"127.0.0.1:8443\"\n[recovery]\nauthority = \"/srv/recovery/authority\"\njournal = \"/srv/recovery/journal\"\ndeltas = \"/srv/recovery/journal/deltas\"\n",
    )
    .unwrap_err();
    assert!(matches!(nested, ConfigError::InvalidRecoveryRoots));
}

#[test]
fn lan_mode_allows_all_interfaces_only_with_an_advertised_host() {
    let config = Config::from_toml(
        "bind = \"0.0.0.0:8443\"\nlan = true\nadvertise_host = \"192.168.1.20\"\n",
    )
    .unwrap();
    assert!(config.filters_peers());
    assert_eq!(config.hub_url(), "https://192.168.1.20:8443");
    assert_eq!(config.certificate_names(), vec!["192.168.1.20".to_owned()]);

    let v6 = Config::from_toml("bind = \"[::]:8443\"\nlan = true\nadvertise_host = \"fd00::20\"\n")
        .unwrap();
    assert_eq!(v6.hub_url(), "https://[fd00::20]:8443");

    let missing = Config::from_toml("bind = \"0.0.0.0:8443\"\nlan = true\n").unwrap_err();
    assert!(
        matches!(missing, ConfigError::MissingAdvertiseHost),
        "{missing:?}"
    );
    // Without lan, all interfaces stay refused, with a hint.
    let no_lan =
        Config::from_toml("bind = \"0.0.0.0:8443\"\nadvertise_host = \"hub.local\"\n").unwrap_err();
    assert!(matches!(no_lan, ConfigError::PublicBind(_)), "{no_lan:?}");
    assert!(no_lan.to_string().contains("lan = true"), "{no_lan}");
    // lan never allows a specific public address.
    let public = Config::from_toml(
        "bind = \"203.0.113.7:8443\"\nlan = true\nadvertise_host = \"x.example\"\n",
    )
    .unwrap_err();
    assert!(matches!(public, ConfigError::PublicBind(_)), "{public:?}");
}

#[test]
fn advertise_host_names_the_url_and_joins_the_certificate_names() {
    let config =
        Config::from_toml("bind = \"10.8.0.1:8443\"\nadvertise_host = \"hub.example.lan\"\n")
            .unwrap();
    assert_eq!(config.hub_url(), "https://hub.example.lan:8443");
    assert_eq!(
        config.certificate_names(),
        vec!["10.8.0.1".to_owned(), "hub.example.lan".to_owned()]
    );
    let same =
        Config::from_toml("bind = \"10.8.0.1:8443\"\nadvertise_host = \"10.8.0.1\"\n").unwrap();
    assert_eq!(same.certificate_names(), vec!["10.8.0.1".to_owned()]);
}

#[test]
fn advertise_host_must_be_a_bare_host_name_or_address() {
    for (bind, host) in [
        ("10.8.0.1:8443", "hub.local"),
        ("10.8.0.1:8443", "my-mac.local."),
        ("10.8.0.1:8443", "localhost"),
        ("0.0.0.0:8443", "192.168.1.20"),
        ("[::]:8443", "fd00::1"),
    ] {
        Config::from_toml(&format!(
            "bind = \"{bind}\"\nlan = true\nadvertise_host = \"{host}\"\n"
        ))
        .unwrap_or_else(|e| panic!("{host} refused: {e}"));
    }
    for host in [
        "",
        "https://hub.local",
        "hub.local:8443",
        "hub.local/x",
        "-hub.local",
        "hub-.local",
        "hub..local",
        "hub local",
        "1.2.3",
        "[fd00::1]",
        "\u{e9}t\u{e9}.local",
    ] {
        let err = Config::from_toml(&format!(
            "bind = \"10.8.0.1:8443\"\nadvertise_host = \"{host}\"\n"
        ))
        .unwrap_err();
        assert!(
            matches!(err, ConfigError::InvalidAdvertiseHost(_)),
            "{host}: {err:?}"
        );
    }
}

#[test]
fn private_peers_are_loopback_private_shared_and_link_local_only() {
    use hub::config::is_private_peer;
    for peer in [
        "127.0.0.1",
        "10.1.2.3",
        "172.31.0.1",
        "192.168.1.30",
        "100.100.1.1",
        "169.254.10.1",
        "::1",
        "fd7a:115c:a1e0::1",
        "fe80::1",
        "::ffff:192.168.1.30",
    ] {
        assert!(is_private_peer(peer.parse().unwrap()), "{peer}");
    }
    for peer in [
        "8.8.8.8",
        "203.0.113.7",
        "172.32.0.1",
        "100.128.0.1",
        "0.0.0.0",
        "224.0.0.1",
        "255.255.255.255",
        "2001:db8::1",
        "2a01:4f8::1",
        "::",
        "ff02::1",
        "::ffff:8.8.8.8",
    ] {
        assert!(!is_private_peer(peer.parse().unwrap()), "{peer}");
    }
}

/// Review blocker: an advertised IP address must be one the listener accepts connections on.
#[test]
fn advertised_address_must_be_reachable_on_the_listener() {
    let load = |bind: &str, host: &str| {
        Config::from_toml(&format!(
            "bind = \"{bind}\"\nlan = true\nadvertise_host = \"{host}\"\n"
        ))
    };
    for (bind, host) in [
        ("0.0.0.0:8443", "fd00::20"),
        ("[::]:8443", "192.168.1.20"),
        ("10.8.0.1:8443", "192.168.1.20"),
        ("[fd00::1]:8443", "fd00::20"),
    ] {
        let err = load(bind, host).unwrap_err();
        assert!(
            matches!(err, ConfigError::UnreachableAdvertiseHost { .. }),
            "{bind} {host}: {err:?}"
        );
        assert!(err.to_string().contains("not reachable"), "{err}");
    }
    for (bind, host) in [
        ("[::]:8443", "fd00::20"),
        ("0.0.0.0:8443", "192.168.1.20"),
        ("192.168.1.20:8443", "192.168.1.20"),
        ("[fd00::20]:8443", "fd00::20"),
        ("0.0.0.0:8443", "hub.local"),
        ("[::]:8443", "hub.local"),
    ] {
        load(bind, host).unwrap_or_else(|e| panic!("{bind} {host}: {e}"));
    }
}

/// Review low: a fully qualified name's trailing dot is dropped, since certificate name checks
/// refuse it in a subject alternative name.
#[test]
fn advertise_host_loses_a_trailing_dot() {
    let config =
        Config::from_toml("bind = \"10.8.0.1:8443\"\nadvertise_host = \"hub.local.\"\n").unwrap();
    assert_eq!(config.advertise_host.as_deref(), Some("hub.local"));
    assert_eq!(config.hub_url(), "https://hub.local:8443");
    assert_eq!(
        config.certificate_names(),
        vec!["10.8.0.1".to_owned(), "hub.local".to_owned()]
    );
}

/// Review residual: port zero cannot be advertised as the pairing destination.
#[test]
fn port_zero_is_refused() {
    let err = Config::from_toml("bind = \"10.8.0.1:0\"\n").unwrap_err();
    assert!(matches!(err, ConfigError::ZeroPort), "{err:?}");
}

/// Review residual: an unspecified advertised address is not a destination a device can reach.
#[test]
fn unspecified_advertised_address_is_refused_on_a_wildcard_listener() {
    for (bind, host) in [("0.0.0.0:8443", "0.0.0.0"), ("[::]:8443", "::")] {
        let err = Config::from_toml(&format!(
            "bind = \"{bind}\"\nlan = true\nadvertise_host = \"{host}\"\n"
        ))
        .unwrap_err();
        assert!(
            matches!(err, ConfigError::UnreachableAdvertiseHost { .. }),
            "{bind} {host}: {err:?}"
        );
    }
}

/// Review residual: parsing and validation each removed one final dot, so two were accepted.
#[test]
fn host_with_two_final_dots_is_refused() {
    for host in ["hub.local..", "my-mac.local.."] {
        let err = Config::from_toml(&format!(
            "bind = \"10.8.0.1:8443\"\nadvertise_host = \"{host}\"\n"
        ))
        .unwrap_err();
        assert!(
            matches!(err, ConfigError::InvalidAdvertiseHost(_)),
            "{host}: {err:?}"
        );
    }
    let one =
        Config::from_toml("bind = \"10.8.0.1:8443\"\nadvertise_host = \"hub.local.\"\n").unwrap();
    assert_eq!(one.host(), "hub.local");
}
