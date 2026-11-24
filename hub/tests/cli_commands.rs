//! `trackex-hub` subcommands, run through the built binary, and `GET /readyz`.

use std::ffi::OsString;
use std::future::IntoFuture;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use hub::cli::{self, Command as Cmd, Invocation};
use hub::store::Store;
use rusqlite::{Connection, params};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// A scratch directory with a config pointing at `hub.sqlite` inside it; removed on drop.
struct Hub {
    dir: PathBuf,
}

impl Hub {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-cli-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let config = format!(
            "bind = \"127.0.0.1:0\"\ndatabase = \"{}\"\n",
            dir.join("hub.sqlite").display()
        );
        std::fs::write(dir.join("hub.toml"), config).unwrap();
        Self { dir }
    }

    fn db(&self) -> PathBuf {
        self.dir.join("hub.sqlite")
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(self.dir.join("hub.toml"))
            .args(args)
            .output()
            .unwrap()
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn parse(args: &[&str]) -> Result<Invocation, String> {
    cli::parse(args.iter().map(OsString::from))
}

fn add_device(db: &Path, id: &str) {
    let conn = Connection::open(db).unwrap();
    conn.execute(
        "INSERT INTO devices (device_id, name, bearer_hash, created_ms, expires_ms, max_expires_ms)
         VALUES (?1, 'Test phone', ?2, 1781420570000, 1789196570000, 1812956570000)",
        params![id, id.as_bytes()],
    )
    .unwrap();
}

#[test]
fn cli_parses_every_subcommand() {
    let cases: [(&[&str], Cmd); 6] = [
        (&["serve"], Cmd::Serve),
        (&["invite"], Cmd::Invite),
        (&["devices"], Cmd::Devices),
        (&["migrate"], Cmd::Migrate),
        (
            &["revoke", "phone-1"],
            Cmd::Revoke {
                device_id: "phone-1".to_owned(),
            },
        ),
        (
            &["backup", "--out", "/var/backups/x"],
            Cmd::Backup {
                out: PathBuf::from("/var/backups/x"),
            },
        ),
    ];
    for (args, command) in cases {
        let parsed = parse(args).unwrap();
        assert_eq!(parsed.command, command, "{args:?}");
        assert_eq!(parsed.config, PathBuf::from(cli::DEFAULT_CONFIG));
    }
    let with_config = parse(&["--config", "/tmp/h.toml", "serve"]).unwrap();
    assert_eq!(with_config.config, PathBuf::from("/tmp/h.toml"));
    assert_eq!(parse(&["--help"]).unwrap().command, Cmd::Help);
}

#[test]
fn cli_refuses_bad_arguments() {
    for args in [
        &[][..],
        &["--config"],
        &["--config", "a", "--config", "b", "serve"],
        &["frobnicate"],
        &["serve", "extra"],
        &["revoke"],
        &["revoke", "a", "b"],
        &["revoke", "--all"],
        &["backup"],
        &["backup", "/x"],
        &["backup", "--out"],
        &["backup", "--out", ""],
        &["backup", "--into", "/x"],
    ] {
        assert!(parse(args).is_err(), "accepted {args:?}");
    }
}

#[test]
fn cli_binary_reports_usage_errors_with_status_2() {
    let hub = Hub::new("usage");
    let out = hub.run(&["frobnicate"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(text(&out.stderr).contains("usage: trackex-hub"));
    let help = hub.run(&["--help"]);
    assert!(help.status.success());
    assert!(text(&help.stdout).contains("backup --out <dir>"));
}

#[test]
fn cli_migrate_creates_and_then_leaves_the_database() {
    let hub = Hub::new("migrate");
    let first = hub.run(&["migrate"]);
    assert!(first.status.success(), "{}", text(&first.stderr));
    let latest = hub::store::migrations::LATEST;
    assert!(text(&first.stdout).contains(&format!(
        "applied {latest} migration(s); schema version {latest}"
    )));
    let again = hub.run(&["migrate"]);
    assert!(again.status.success());
    assert!(text(&again.stdout).contains("applied 0 migration(s)"));
}

#[test]
fn cli_reports_a_bad_config() {
    let hub = Hub::new("badconfig");
    std::fs::write(hub.dir.join("hub.toml"), "bind = \"0.0.0.0:1\"\n").unwrap();
    let out = hub.run(&["migrate"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains("refusing bind address"));
    assert!(!hub.db().exists());
}

#[test]
fn cli_backup_writes_a_snapshot_and_refuses_a_missing_database() {
    let hub = Hub::new("backup");
    let out_dir = hub.dir.join("snapshots");
    let missing = hub.run(&["backup", "--out", out_dir.to_str().unwrap()]);
    assert_eq!(missing.status.code(), Some(1));
    assert!(!hub.db().exists(), "backup must not create a database");

    drop(Store::open(&hub.db()).unwrap());
    add_device(&hub.db(), "phone-1");
    let out = hub.run(&["backup", "--out", out_dir.to_str().unwrap()]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    let path = PathBuf::from(text(&out.stdout).trim());
    assert!(path.starts_with(&out_dir));
    let name = path.file_name().unwrap().to_str().unwrap();
    assert!(
        name.starts_with("trackex-") && name.ends_with("Z.sqlite"),
        "{name}"
    );
    let copy = Connection::open(&path).unwrap();
    let devices: i64 = copy
        .query_row("SELECT count(*) FROM devices", [], |r| r.get(0))
        .unwrap();
    assert_eq!(devices, 1);
}

#[test]
fn cli_devices_lists_and_revoke_revokes() {
    let hub = Hub::new("devices");
    let missing = hub.run(&["devices"]);
    assert_eq!(
        missing.status.code(),
        Some(1),
        "devices needs an existing database"
    );

    drop(Store::open(&hub.db()).unwrap());
    add_device(&hub.db(), "phone-1");
    let list = hub.run(&["devices"]);
    assert!(list.status.success(), "{}", text(&list.stderr));
    let listed = text(&list.stdout);
    assert!(
        listed.contains("phone-1\tTest phone\t2026-06-14T07:02:50Z\t2026-09-12T07:02:50Z\tactive"),
        "{listed}"
    );

    let revoked = hub.run(&["revoke", "phone-1"]);
    assert!(revoked.status.success());
    assert!(text(&revoked.stdout).contains("revoked phone-1"));
    assert!(text(&hub.run(&["devices"]).stdout).contains("\trevoked 20"));
    let again = hub.run(&["revoke", "phone-1"]);
    assert!(again.status.success());
    assert!(text(&again.stdout).contains("already revoked"));

    let unknown = hub.run(&["revoke", "nobody"]);
    assert_eq!(unknown.status.code(), Some(1));
    assert!(text(&unknown.stderr).contains("unknown device"));
}

#[test]
fn cli_invite_is_refused_until_serve_created_the_certificate() {
    let hub = Hub::new("invite");
    let out = hub.run(&["invite"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains("start the hub once"));
}

async fn get(addr: std::net::SocketAddr, path: &str) -> String {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    let req = format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).await.unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).await.unwrap();
    response
}

#[tokio::test]
async fn cli_readyz_reports_database_readiness() {
    let hub = Hub::new("readyz");
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let db = hub.db();
    let server = tokio::spawn(axum::serve(listener, cli::app(db.clone())).into_future());

    // No database yet: not ready, and the probe creates nothing.
    let missing = get(addr, "/readyz").await;
    assert!(missing.starts_with("HTTP/1.1 503"), "{missing}");
    assert!(missing.contains(r#""code":"not_ready""#), "{missing}");
    assert!(
        missing.contains(r#""message":"database not ready""#),
        "{missing}"
    );
    assert!(
        !missing.contains(&db.to_string_lossy().to_string()),
        "{missing}"
    );
    assert!(get(addr, "/healthz").await.starts_with("HTTP/1.1 200"));

    assert!(!db.exists());
    drop(Store::open(&db).unwrap());
    let ready = get(addr, "/readyz").await;
    assert!(ready.starts_with("HTTP/1.1 200"), "{ready}");
    assert!(ready.ends_with(r#"{"status":"ready"}"#), "{ready}");

    // A database from a newer hub is not ready either.
    Connection::open(&db)
        .unwrap()
        .pragma_update(None, "user_version", 99)
        .unwrap();
    let newer = get(addr, "/readyz").await;
    assert!(newer.starts_with("HTTP/1.1 503"), "{newer}");
    assert!(
        newer.contains(r#""message":"database not ready""#),
        "{newer}"
    );
    assert!(!newer.contains("schema version 99"), "{newer}");

    server.abort();
}
