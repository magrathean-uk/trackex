//! `trackex-hub` subcommands, run through the built binary, and `GET /readyz`.

#[path = "support/cli_process.rs"]
mod cli_process;

use std::ffi::OsString;
use std::future::IntoFuture;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use cli_process::ServeChild;
use hub::cli::{self, Command as Cmd, Invocation};
use hub::store::Store;
use rusqlite::{Connection, params};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// A scratch directory with a config pointing at `hub.sqlite` inside it; removed on drop.
struct Hub {
    dir: PathBuf,
    /// What drop removes: `dir` or a directory above it.
    root: PathBuf,
}

impl Hub {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-cli-{tag}-{}", std::process::id()));
        Self::at(dir.clone(), dir)
    }

    /// A hub in `root/Support/Trackex Hub`, laid out as the Mac app lays out its own.
    fn nested(tag: &str) -> Self {
        let root = std::env::temp_dir().join(format!("trackex-cli-{tag}-{}", std::process::id()));
        Self::at(root.join("Support/Trackex Hub"), root)
    }

    fn at(dir: PathBuf, root: PathBuf) -> Self {
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&dir).unwrap();
        // `serve` and `migrate` refuse a state directory other users can open.
        set_mode(&dir, 0o700);
        let config = format!(
            "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\n",
            free_port(),
            dir.join("hub.sqlite").display()
        );
        std::fs::write(dir.join("hub.toml"), config).unwrap();
        Self { dir, root }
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
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// A free loopback port: a configuration cannot name port 0, so tests that need "any port" take
/// one here and release it before the hub binds it.
fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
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
         VALUES (?1, 'Test phone', ?2, 1781420570000, 4102444800000, 4133980800000)",
        params![id, id.as_bytes()],
    )
    .unwrap();
}

#[test]
fn cli_parses_every_subcommand() {
    let cases: [(&[&str], Cmd); 17] = [
        (&["serve"], Cmd::Serve),
        (
            &["invite"],
            Cmd::Invite {
                qr: false,
                minutes: None,
            },
        ),
        (
            &["invite", "--qr"],
            Cmd::Invite {
                qr: true,
                minutes: None,
            },
        ),
        (
            &["invite", "--minutes", "5", "--qr"],
            Cmd::Invite {
                qr: true,
                minutes: Some(5),
            },
        ),
        (&["invite", "--cancel"], Cmd::CancelInvitations),
        (&["status"], Cmd::Status),
        (&["--version"], Cmd::Version),
        (&["version"], Cmd::Version),
        (
            &["init"],
            Cmd::Init {
                port: cli::DEFAULT_PORT,
                advertise_host: None,
                database: None,
            },
        ),
        (
            &[
                "init",
                "--advertise-host",
                "hub.local",
                "--port",
                "9443",
                "--database",
                "/srv/t.sqlite",
            ],
            Cmd::Init {
                port: 9443,
                advertise_host: Some("hub.local".to_owned()),
                database: Some(PathBuf::from("/srv/t.sqlite")),
            },
        ),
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
                keep: None,
            },
        ),
        (
            &["backup", "--keep", "14", "--out", "/var/backups/x"],
            Cmd::Backup {
                out: PathBuf::from("/var/backups/x"),
                keep: Some(14),
            },
        ),
        (&["new-identity", "--yes"], Cmd::NewIdentity),
        (&["remove-data", "--yes"], Cmd::RemoveData),
    ];
    for (args, command) in cases {
        let parsed = parse(args).unwrap();
        assert_eq!(parsed.command, command, "{args:?}");
        assert_eq!(parsed.config, cli::default_config());
    }
    let with_config = parse(&["--config", "/tmp/h.toml", "serve"]).unwrap();
    assert_eq!(with_config.config, PathBuf::from("/tmp/h.toml"));
    assert_eq!(parse(&["--help"]).unwrap().command, Cmd::Help);
}

#[test]
fn setup_commands_reject_an_explicit_config() {
    for args in [
        &["--config", "selected", "setup"][..],
        &["--config", "selected", "setup", "--uninstall"][..],
        &[
            "--config",
            "selected",
            "setup",
            "--uninstall",
            "--delete-data",
        ][..],
    ] {
        assert!(parse(args).is_err(), "accepted {args:?}");
    }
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
        &["backup", "--keep", "3"],
        &["backup", "--out", "/x", "--keep", "0"],
        &["backup", "--out", "/x", "--keep"],
        &["invite", "--cancel", "--qr"],
        &["new-identity"],
        &["invite", "--qr", "--qr"],
        &["invite", "--minutes"],
        &["invite", "--minutes", "0"],
        &["invite", "--minutes", "1441"],
        &["invite", "--minutes", "-5"],
        &["invite", "--png"],
        &["status", "extra"],
        &["--version", "extra"],
        &["init", "--port", "0"],
        &["init", "--port", "70000"],
        &["init", "--advertise-host", "https://hub.local"],
        &["init", "--advertise-host", "hub.local:8443"],
        &["init", "--database"],
        &["init", "--lan"],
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

/// A command run before `setup` names the command that comes first.
#[test]
fn cli_a_missing_config_names_the_next_step() {
    let hub = Hub::new("noconfig");
    std::fs::remove_file(hub.dir.join("hub.toml")).unwrap();
    for command in ["invite", "status", "devices", "serve"] {
        let out = hub.run(&[command]);
        assert_eq!(out.status.code(), Some(1), "{command}");
        let stderr = text(&out.stderr);
        assert!(stderr.contains("hub.toml"), "{stderr}");
        assert!(stderr.contains("trackex-hub setup"), "{stderr}");
    }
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

/// `--keep` deletes the oldest snapshots beyond the number and nothing the owner named themselves,
/// and `status` says when the last backup was.
#[test]
fn cli_backup_keeps_the_newest_and_status_shows_the_last_one() {
    let hub = Hub::new("backup-keep");
    drop(Store::open(&hub.db()).unwrap());
    assert_eq!(status_json(&hub)["last_backup"], serde_json::Value::Null);
    let out_dir = hub.dir.join("snapshots");
    std::fs::create_dir(&out_dir).unwrap();
    let old = |stamp: &str| out_dir.join(format!("trackex-{stamp}.sqlite"));
    for stamp in ["20260101T000000Z", "20260102T000000Z", "20260103T000000Z"] {
        std::fs::write(old(stamp), b"old").unwrap();
    }
    let own = out_dir.join("trackex-before-the-move.sqlite");
    std::fs::write(&own, b"mine").unwrap();

    let out = hub.run(&["backup", "--out", out_dir.to_str().unwrap(), "--keep", "2"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    let printed = text(&out.stdout);
    assert_eq!(printed.lines().count(), 1, "{printed}");
    assert!(Path::new(printed.trim()).exists());
    assert!(!old("20260101T000000Z").exists() && !old("20260102T000000Z").exists());
    assert!(old("20260103T000000Z").exists() && own.exists());

    let last = status_json(&hub)["last_backup"].clone();
    let last = last.as_str().expect("no time of the last backup");
    let stamp = last.replace(['-', ':'], "");
    assert!(printed.contains(&stamp), "{printed} is not from {last}");
}

/// A restored hub can run on a snapshot under its own name; `--keep` never takes that one for a copy.
#[test]
fn cli_backup_never_deletes_the_database_it_copies() {
    let hub = Hub::new("backup-live");
    let live = hub.dir.join("trackex-20260101T000000Z.sqlite");
    drop(Store::open(&live).unwrap());
    let config = format!(
        "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\n",
        free_port(),
        live.display()
    );
    std::fs::write(hub.dir.join("hub.toml"), config).unwrap();

    let dir = hub.dir.to_str().unwrap();
    let out = hub.run(&["backup", "--out", dir, "--keep", "1"]);
    assert!(live.exists(), "{}", text(&out.stderr));
    // The copy is there; only the clearing up is refused, with the reason.
    assert_eq!(out.status.code(), Some(1));
    assert!(Path::new(text(&out.stdout).trim()).exists());
    assert!(
        text(&out.stderr).contains("no older one was removed"),
        "{}",
        text(&out.stderr)
    );
}

/// Review residual: a pairing whose bearer validity has ended is not listed as active.
#[test]
fn cli_devices_labels_a_pairing_with_no_valid_bearer_expired() {
    let hub = Hub::new("devices-expired");
    drop(Store::open(&hub.db()).unwrap());
    add_device(&hub.db(), "phone-live");
    let conn = Connection::open(hub.db()).unwrap();
    for (id, expires, max, grace) in [
        // The current bearer has lapsed and nothing else is valid.
        (
            "phone-idle",
            1_700_000_100_000_i64,
            4_133_980_800_000_i64,
            None,
        ),
        // The pairing's maximum lifetime is over.
        ("phone-max", 4_102_444_800_000, 1_700_000_200_000, None),
        // The current bearer has lapsed but the previous one is still in its grace period.
        (
            "phone-grace",
            1_700_000_300_000,
            4_133_980_800_000,
            Some(4_102_444_800_000_i64),
        ),
    ] {
        conn.execute(
            "INSERT INTO devices (device_id, name, bearer_hash, created_ms, expires_ms,
                                  max_expires_ms, previous_bearer_hash, previous_valid_until_ms)
             VALUES (?1, 'Test phone', ?2, 1781420570000, ?3, ?4, ?5, ?6)",
            params![
                id,
                id.as_bytes(),
                expires,
                max,
                grace.map(|_| format!("{id}-old").into_bytes()),
                grace
            ],
        )
        .unwrap();
    }
    drop(conn);
    let listed = text(&hub.run(&["devices"]).stdout);
    let status = |id: &str| {
        listed
            .lines()
            .find(|line| line.starts_with(id))
            .and_then(|line| line.rsplit('\t').next())
            .unwrap_or_else(|| panic!("{id} missing: {listed}"))
            .to_owned()
    };
    assert_eq!(status("phone-live"), "active");
    assert_eq!(status("phone-idle"), "expired");
    assert_eq!(status("phone-max"), "expired");
    assert_eq!(status("phone-grace"), "active");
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
        listed.contains("phone-1\tTest phone\t2026-06-14T07:02:50Z\t2100-01-01T00:00:00Z\tactive"),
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

/// A hub with the database and certificate `invite` needs, without a running `serve`.
fn invitable(tag: &str) -> Hub {
    let hub = Hub::new(tag);
    drop(Store::open(&hub.db()).unwrap());
    let (cert, key) = hub::tls::paths_for(&hub.db());
    hub::tls::load_or_create(&cert, &key, &["127.0.0.1".to_owned()]).unwrap();
    hub
}

// The assertions here name no output: it holds a pairing code.
#[test]
fn cli_invite_puts_the_result_on_stdout_and_only_diagnostics_on_stderr() {
    let hub = invitable("invite-streams");
    for qr in [false, true] {
        let args: &[&str] = if qr { &["invite", "--qr"] } else { &["invite"] };
        let out = hub.run(args);
        assert!(out.status.success(), "invite failed, qr: {qr}");
        let stdout = String::from_utf8(out.stdout).unwrap();
        let line = stdout.lines().last().unwrap();
        let expected = if qr {
            format!("{}\n{line}\n", cli::qr_text(line, false).unwrap())
        } else {
            format!("{line}\n")
        };
        assert!(stdout == expected, "stdout is not the result, qr: {qr}");
        let Ok(value) = serde_json::from_str::<serde_json::Value>(line) else {
            panic!("the line is not JSON, qr: {qr}");
        };
        let code = value["code"].as_str().expect("the line has no code");
        let stderr = text(&out.stderr);
        assert!(!stderr.contains(code), "the code is on stderr, qr: {qr}");
        assert!(
            stderr.contains("certificate fingerprint"),
            "no fingerprint on stderr, qr: {qr}"
        );
    }
}

/// A reader that went away is an ordinary error, not a panic.
#[cfg(unix)]
#[test]
fn cli_invite_reports_a_closed_stdout_without_the_result() {
    let hub = invitable("invite-closed");
    for args in [&["invite"][..], &["invite", "--qr"]] {
        let (reader, writer) = std::io::pipe().unwrap();
        drop(reader);
        let out = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(hub.dir.join("hub.toml"))
            .args(args)
            .stdout(writer)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(1), "{args:?}");
        let stderr = text(&out.stderr);
        assert!(
            stderr.contains("cannot write the invitation to standard output (BrokenPipe)"),
            "no safe error, {args:?}"
        );
        for part in ["panicked", "hub_url", "\"code\"", "\u{2588}"] {
            assert!(!stderr.contains(part), "{part} on stderr, {args:?}");
        }
    }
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

impl Hub {
    /// A scratch hub whose config binds `bind`.
    fn with_bind(tag: &str, bind: &str) -> Self {
        let hub = Self::new(tag);
        let config = format!("bind = \"{bind}\"\ndatabase = \"{}\"\n", hub.db().display());
        std::fs::write(hub.dir.join("hub.toml"), config).unwrap();
        hub
    }

    /// Starts `serve` and waits (up to 30 s) for a stderr line containing `wanted`.
    fn spawn_serve_until(&self, wanted: &str) -> ServeChild {
        use std::io::{BufRead, BufReader};
        let mut child = ServeChild::spawn(
            Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
                .arg("--config")
                .arg(self.dir.join("hub.toml"))
                .arg("serve")
                .stderr(std::process::Stdio::piped()),
        );
        let stderr = child.take_stderr().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                let _ = tx.send(line);
            }
        });
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
        loop {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            match rx.recv_timeout(left) {
                Ok(line) if line.contains(wanted) => return child,
                Ok(_) => {}
                Err(_) => panic!("serve never printed {wanted:?}: {:?}", child.stop()),
            }
        }
    }
}

/// A database one migration behind this build.
fn previous_schema(db: &Path) -> u32 {
    let conn = Connection::open(db).unwrap();
    let previous = hub::store::migrations::LATEST - 1;
    for sql in &hub::store::migrations::MIGRATIONS[..previous as usize] {
        conn.execute_batch(sql).unwrap();
    }
    conn.pragma_update(None, "user_version", previous).unwrap();
    set_mode(db, 0o600);
    previous
}

fn set_mode(path: &Path, mode: u32) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    }
    #[cfg(not(unix))]
    let _ = (path, mode);
}

#[cfg(unix)]
fn mode_of(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).unwrap().permissions().mode() & 0o777
}

/// The binary run with a umask of 022 (the macOS and Linux default for a login shell).
#[cfg(unix)]
fn run_with_umask_022(args: &[&std::ffi::OsStr]) -> Output {
    Command::new("/bin/sh")
        .arg("-c")
        .arg("umask 022; exec \"$0\" \"$@\"")
        .arg(env!("CARGO_BIN_EXE_trackex-hub"))
        .args(args)
        .output()
        .unwrap()
}

fn schema_version(db: &Path) -> u32 {
    Connection::open(db)
        .unwrap()
        .pragma_query_value(None, "user_version", |r| r.get(0))
        .unwrap()
}

/// Issue #2: a start that cannot reserve its listener leaves the schema alone.
#[test]
fn cli_serve_that_cannot_bind_leaves_the_schema_alone() {
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let hub = Hub::with_bind("bind-taken", &taken.local_addr().unwrap().to_string());
    let previous = previous_schema(&hub.db());
    let out = hub.run(&["serve"]);
    assert_eq!(out.status.code(), Some(1), "{}", text(&out.stderr));
    assert!(
        text(&out.stderr).contains("cannot bind"),
        "{}",
        text(&out.stderr)
    );
    assert_eq!(schema_version(&hub.db()), previous);
}

/// Issue #2: one owner per database. While `serve` runs, `migrate` and a second `serve` are
/// refused without touching it.
#[test]
fn cli_migrate_and_a_second_serve_are_refused_while_serve_owns_the_database() {
    let hub = Hub::new("owner");
    let mut serving = hub.spawn_serve_until("listening on");
    let migrate = hub.run(&["migrate"]);
    let second = hub.run(&["serve"]);
    let _ = serving.stop();
    assert_eq!(migrate.status.code(), Some(1), "{}", text(&migrate.stdout));
    assert!(
        text(&migrate.stderr).contains("in use by another trackex-hub process"),
        "{}",
        text(&migrate.stderr)
    );
    assert_eq!(second.status.code(), Some(1));
    assert!(text(&second.stderr).contains("in use by another trackex-hub process"));
    // Once the owner has gone, migrate runs again.
    let after = hub.run(&["migrate"]);
    assert!(after.status.success(), "{}", text(&after.stderr));
}

/// Issue #190: the Mac app's Delete Data removed the data directory after stopping only its own
/// LaunchAgent, so a hub started from the same config in a terminal lost its files under it.
/// `remove-data` takes the removal lock `serve` holds: refused while a hub runs, files kept.
#[test]
fn cli_remove_data_is_refused_while_a_hub_holds_the_database() {
    let hub = Hub::nested("remove-data");
    let mut serving = hub.spawn_serve_until("listening on");
    let refused = hub.run(&["remove-data", "--yes"]);
    let still_there = hub.db().exists() && hub.dir.join("hub.toml").exists();
    let _ = serving.stop();
    assert_eq!(refused.status.code(), Some(1), "{}", text(&refused.stdout));
    assert!(
        text(&refused.stderr).contains("in use by a running hub"),
        "{}",
        text(&refused.stderr)
    );
    assert!(still_there, "a running hub's files were removed");

    assert_eq!(hub.run(&["remove-data"]).status.code(), Some(2));
    // A file the hub never writes there: the directory is not only the hub's.
    std::fs::write(hub.dir.join("notes.txt"), "mine").unwrap();
    let foreign = hub.run(&["remove-data", "--yes"]);
    assert_eq!(foreign.status.code(), Some(1));
    assert!(
        text(&foreign.stderr).contains("notes.txt"),
        "{}",
        text(&foreign.stderr)
    );
    assert!(hub.db().exists());
    std::fs::remove_file(hub.dir.join("notes.txt")).unwrap();
    let removed = hub.run(&["remove-data", "--yes"]);
    assert!(removed.status.success(), "{}", text(&removed.stderr));
    assert!(!hub.dir.exists());
    assert!(
        hub.root.join("Support").exists(),
        "only the hub's directory goes"
    );

    // A database kept elsewhere than beside the config is never removed this way.
    let other = Hub::nested("remove-data-apart");
    let elsewhere = other.root.join("elsewhere.sqlite");
    std::fs::write(
        other.dir.join("hub.toml"),
        format!(
            "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\n",
            free_port(),
            elsewhere.display()
        ),
    )
    .unwrap();
    let apart = other.run(&["remove-data", "--yes"]);
    assert_eq!(apart.status.code(), Some(1));
    assert!(text(&apart.stderr).contains("not beside the config"));
    assert!(other.dir.join("hub.toml").exists());

    // Nor when the hub refuses the config for something else: it still says where the history is.
    std::fs::write(
        other.dir.join("hub.toml"),
        format!(
            "bind = \"nonsense\"\ndatabase = \"{}\"\n",
            elsewhere.display()
        ),
    )
    .unwrap();
    let refused = other.run(&["remove-data", "--yes"]);
    assert_eq!(refused.status.code(), Some(1));
    assert!(
        text(&refused.stderr).contains("not beside the config"),
        "{}",
        text(&refused.stderr)
    );
    assert!(other.dir.join("hub.toml").exists());

    // A config that no longer loads runs no hub; its directory still goes, under the lock of the
    // default database beside it.
    std::fs::write(other.dir.join("hub.toml"), "not toml [").unwrap();
    let broken = other.run(&["remove-data", "--yes"]);
    assert!(broken.status.success(), "{}", text(&broken.stderr));
    assert!(!other.dir.exists());
}

/// Round 2 review (blocker): `pre-upgrade/` was accepted by name and removed recursively, so a
/// recovery hub running from a copy under it lost its database. Only snapshot files are taken
/// out of it, one by one; anything else there, a directory above all, refuses the removal.
#[test]
fn cli_remove_data_never_recurses_into_pre_upgrade() {
    let hub = Hub::nested("remove-data-recovery");
    drop(Store::open(&hub.db()).unwrap());
    let snapshots = hub.dir.join("pre-upgrade");
    std::fs::create_dir(&snapshots).unwrap();
    let snapshot = snapshots.join("trackex-20260101T000000Z.sqlite");
    std::fs::write(&snapshot, "older").unwrap();
    // Finder's folder file is no reason to refuse.
    std::fs::write(snapshots.join(".DS_Store"), "").unwrap();
    let recovery = Hub::at(snapshots.join("recovery"), snapshots.join("recovery"));
    let mut serving = recovery.spawn_serve_until("listening on");
    let refused = hub.run(&["remove-data", "--yes"]);
    let kept = recovery.db().exists() && snapshot.exists() && hub.db().exists();
    let _ = serving.stop();
    assert_eq!(refused.status.code(), Some(1), "{}", text(&refused.stdout));
    assert!(
        text(&refused.stderr).contains("recovery"),
        "{}",
        text(&refused.stderr)
    );
    assert!(
        kept,
        "a recovery hub's files under pre-upgrade were removed"
    );

    // A stray file among the snapshots refuses too.
    // The recovery hub gone, with the outer lock it left beside its directory.
    std::fs::remove_dir_all(snapshots.join("recovery")).unwrap();
    for entry in std::fs::read_dir(&snapshots).unwrap() {
        let path = entry.unwrap().path();
        if path
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with(".recovery")
        {
            std::fs::remove_file(path).unwrap();
        }
    }
    std::fs::write(snapshots.join("notes.txt"), "mine").unwrap();
    let stray = hub.run(&["remove-data", "--yes"]);
    assert_eq!(stray.status.code(), Some(1));
    assert!(
        text(&stray.stderr).contains("notes.txt"),
        "{}",
        text(&stray.stderr)
    );
    assert!(snapshot.exists());

    std::fs::remove_file(snapshots.join("notes.txt")).unwrap();
    // Round 2 verify: a snapshot killed mid-VACUUM leaves its staging file and that file's
    // journal; both are the hub's.
    let staged = ".trackex-20260102T000000Z.sqlite.123-0.partial";
    std::fs::write(snapshots.join(staged), "half").unwrap();
    std::fs::write(snapshots.join(format!("{staged}-journal")), "journal").unwrap();
    let removed = hub.run(&["remove-data", "--yes"]);
    assert!(removed.status.success(), "{}", text(&removed.stderr));
    assert!(!hub.dir.exists());
}

/// Round 2 verify (low): `pre-upgrade` kept elsewhere through a symbolic link refused the
/// removal. The link is unlinked as an entry; what it leads to is never read or removed.
#[test]
fn cli_remove_data_unlinks_a_linked_pre_upgrade_and_keeps_its_target() {
    let hub = Hub::nested("remove-data-linked");
    drop(Store::open(&hub.db()).unwrap());
    let external = hub.root.join("external-backups");
    std::fs::create_dir(&external).unwrap();
    let kept = external.join("trackex-20260101T000000Z.sqlite");
    std::fs::write(&kept, "older").unwrap();
    std::fs::write(external.join("notes.txt"), "mine").unwrap();
    std::os::unix::fs::symlink(&external, hub.dir.join("pre-upgrade")).unwrap();
    let removed = hub.run(&["remove-data", "--yes"]);
    assert!(removed.status.success(), "{}", text(&removed.stderr));
    assert!(!hub.dir.exists());
    assert!(kept.exists() && external.join("notes.txt").exists());
}

/// Issue #2: `migrate` refuses while something already listens on the configured address (a
/// running hub from before the lock holds no lock, but it holds its address).
#[test]
fn cli_migrate_is_refused_while_the_bind_address_is_in_use() {
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let hub = Hub::with_bind("migrate-taken", &taken.local_addr().unwrap().to_string());
    let previous = previous_schema(&hub.db());
    let out = hub.run(&["migrate"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(
        text(&out.stderr).contains("stop the running hub"),
        "{}",
        text(&out.stderr)
    );
    assert_eq!(schema_version(&hub.db()), previous);
}

/// Lead ruling: `migrate` holds the configured address itself, so one it cannot reserve (here an
/// address not present on the host) refuses with a clear message and creates nothing.
#[test]
fn cli_migrate_is_refused_when_it_cannot_reserve_the_bind_address() {
    let hub = Hub::with_bind("migrate-absent", "10.254.254.254:47123");
    let out = hub.run(&["migrate"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(
        stderr.contains("cannot reserve 10.254.254.254:47123"),
        "{stderr}"
    );
    assert!(stderr.contains("stop the running hub"), "{stderr}");
    assert!(!hub.db().exists());
}

/// Review blocker: a lock sidecar this user cannot write (left by `migrate` run as another user,
/// simulated with mode 0444) stops neither `migrate` nor `serve`, and still excludes a second
/// owner.
#[cfg(unix)]
#[test]
fn cli_a_read_only_lock_sidecar_stops_neither_migrate_nor_serve() {
    use std::os::unix::fs::PermissionsExt;
    let hub = Hub::new("readonly-lock");
    let sidecar = hub.dir.join("hub.sqlite.lock");
    std::fs::write(&sidecar, b"").unwrap();
    std::fs::set_permissions(&sidecar, std::fs::Permissions::from_mode(0o444)).unwrap();

    let migrate = hub.run(&["migrate"]);
    assert!(migrate.status.success(), "{}", text(&migrate.stderr));
    let mut serving = hub.spawn_serve_until("listening on");
    let second = hub.run(&["migrate"]);
    let _ = serving.stop();
    assert_eq!(second.status.code(), Some(1));
    assert!(
        text(&second.stderr).contains("in use by another trackex-hub process"),
        "{}",
        text(&second.stderr)
    );
    let mode = std::fs::metadata(&sidecar).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o444);
}

/// Review medium: a symlink to the database, or a database reached through a symlinked
/// directory before it exists, shares the real path's lock.
#[cfg(unix)]
#[test]
fn database_lock_is_shared_by_every_alias_of_one_database() {
    let hub = Hub::new("lock-alias");
    let real_dir = hub.dir.join("real");
    std::fs::create_dir(&real_dir).unwrap();
    let db = real_dir.join("hub.sqlite");
    let dir_alias = hub.dir.join("alias-dir");
    std::os::unix::fs::symlink(&real_dir, &dir_alias).unwrap();

    // Not created yet: the directory is resolved.
    let held = hub::cli::lock_database(&db).unwrap();
    let refused = hub::cli::lock_database(&dir_alias.join("hub.sqlite"));
    assert!(refused.unwrap_err().0.contains("in use"));
    drop(held);

    // Created: a symlink to the file shares the lock too.
    drop(Store::open(&db).unwrap());
    let file_alias = hub.dir.join("alias.sqlite");
    std::os::unix::fs::symlink(&db, &file_alias).unwrap();
    let held = hub::cli::lock_database(&file_alias).unwrap();
    let refused = hub::cli::lock_database(&db);
    assert!(refused.unwrap_err().0.contains("in use"));
    drop(held);
    assert!(hub::cli::lock_database(&db).is_ok());
    assert!(!hub.dir.join("alias.sqlite.lock").exists());
}

/// Issue #66: a bind address not present yet (a private address no test host holds) keeps
/// `serve` running and retrying instead of exiting; nothing is migrated while it waits.
#[test]
fn cli_serve_waits_for_a_late_bind_address() {
    let hub = Hub::with_bind("late-address", "10.254.254.254:47123");
    let mut waiting = hub.spawn_serve_until("not available yet");
    std::thread::sleep(hub::cli::BIND_RETRY + std::time::Duration::from_millis(500));
    let still_running = waiting.try_wait().unwrap().is_none();
    let _ = waiting.stop();
    assert!(still_running);
    assert!(!hub.db().exists());
}

/// Issue #66: only a missing address is retried, with the delay between attempts.
#[test]
fn bind_when_available_retries_only_a_missing_address() {
    use std::io::{Error, ErrorKind};
    let addr: std::net::SocketAddr = "127.0.0.1:0".parse().unwrap();
    let delay = std::time::Duration::from_millis(20);
    let mut attempts = 0;
    let started = std::time::Instant::now();
    let listener = hub::cli::bind_when_available(addr, delay, |a| {
        attempts += 1;
        if attempts < 4 {
            Err(Error::from(ErrorKind::AddrNotAvailable))
        } else {
            std::net::TcpListener::bind(a)
        }
    })
    .unwrap();
    assert_eq!(attempts, 4);
    assert!(started.elapsed() >= delay * 3);
    assert!(listener.local_addr().is_ok());

    let mut tries = 0;
    let refused = hub::cli::bind_when_available(addr, delay, |_| {
        tries += 1;
        Err(Error::from(ErrorKind::AddrInUse))
    });
    assert!(refused.unwrap_err().0.contains("cannot bind"));
    assert_eq!(tries, 1);
}

/// Pages this connection has read from the file since it opened.
fn cache_misses(conn: &Connection) -> i32 {
    let (mut current, mut high) = (0, 0);
    // SAFETY: the handle is the live connection's; the call only reads its counters.
    let rc = unsafe {
        rusqlite::ffi::sqlite3_db_status(
            conn.handle(),
            rusqlite::ffi::SQLITE_DBSTATUS_CACHE_MISS,
            &mut current,
            &mut high,
            0,
        )
    };
    assert_eq!(rc, 0);
    current
}

/// Issue #4: readiness reads a bounded part of the points table, so a probe costs the same at any
/// history size, and accepts an empty table.
#[test]
fn readiness_reads_a_bounded_part_of_the_points() {
    let hub = Hub::new("ready-bounded");
    let mut store = Store::open(&hub.db()).unwrap();
    assert_eq!(cli::connection_ready(store.conn()), Ok(()));
    let tx = store.conn_mut().transaction().unwrap();
    for i in 0..50_000_i64 {
        tx.execute(
            "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
             VALUES ('d', ?1, 0, '2026-06-14', 50.0, 10.0, 5.0, 1.0, -1.0, 'phone', 0, 0, 0)",
            params![1_781_395_200_000 + i * 1000],
        )
        .unwrap();
    }
    tx.commit().unwrap();
    drop(store);
    let conn = Connection::open(hub.db()).unwrap();
    let pages: i64 = conn
        .pragma_query_value(None, "page_count", |r| r.get(0))
        .unwrap();
    assert!(pages > 500, "{pages}");
    let before = cache_misses(&conn);
    assert_eq!(cli::connection_ready(&conn), Ok(()));
    let read = cache_misses(&conn) - before;
    assert!(read < 20, "readiness read {read} pages");
    assert_eq!(cli::database_ready(&hub.db()), Ok(()));
}

#[test]
fn cli_version_prints_the_package_version_without_a_config() {
    let out = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
        .args(["--config", "/nonexistent/hub.toml", "--version"])
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(
        text(&out.stdout),
        concat!("trackex-hub ", env!("CARGO_PKG_VERSION"), "\n")
    );
}

#[cfg(target_os = "macos")]
#[test]
fn default_paths_are_per_user_on_macos() {
    let home = PathBuf::from(std::env::var_os("HOME").unwrap());
    let dir = home.join("Library/Application Support/Trackex Hub");
    assert_eq!(cli::default_config(), dir.join("config.toml"));
    assert_eq!(cli::default_database(), dir.join("trackex.sqlite"));
}

#[cfg(not(target_os = "macos"))]
#[test]
fn default_paths_are_the_system_service_paths_elsewhere() {
    assert_eq!(cli::default_config(), PathBuf::from(cli::DEFAULT_CONFIG));
    assert_eq!(
        cli::default_database(),
        PathBuf::from(hub::config::DEFAULT_DATABASE)
    );
}

#[test]
fn cli_init_writes_a_lan_config_once() {
    let hub = Hub::new("init");
    let config = hub.dir.join("new").join("hub.toml");
    let db = hub.dir.join("data").join("hub.sqlite");
    let run = || {
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(&config)
            .args(["init", "--advertise-host", "hub.local", "--port", "9443"])
            .arg("--database")
            .arg(&db)
            .output()
            .unwrap()
    };
    let out = run();
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert!(
        text(&out.stdout).contains("https://hub.local:9443"),
        "{}",
        text(&out.stdout)
    );
    let loaded = hub::config::Config::load(&config).unwrap();
    assert_eq!(loaded.bind, "0.0.0.0:9443".parse().unwrap());
    assert!(loaded.lan);
    assert!(loaded.backup_before_upgrade);
    assert_eq!(loaded.advertise_host.as_deref(), Some("hub.local"));
    assert_eq!(loaded.database, db);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(db.parent().unwrap())
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o700);
    }

    let before = std::fs::read(&config).unwrap();
    let again = run();
    assert_eq!(again.status.code(), Some(1));
    assert!(text(&again.stderr).contains("already exists"));
    assert_eq!(std::fs::read(&config).unwrap(), before);
}

#[test]
fn cli_init_can_retry_after_an_interrupted_write() {
    let hub = Hub::new("interrupted-init");
    let config = hub.dir.join("new-config.toml");
    let loopback = std::net::Ipv4Addr::LOCALHOST.to_string();
    let database = hub.db();
    let args = [
        "--config",
        config.to_str().unwrap(),
        "init",
        "--advertise-host",
        &loopback,
        "--database",
        database.to_str().unwrap(),
    ];
    let interrupted = Command::new("sh")
        .args(["-c", "ulimit -f 0 && exec \"$@\"", "sh"])
        .arg(env!("CARGO_BIN_EXE_trackex-hub"))
        .args(args)
        .output()
        .unwrap();
    assert!(!interrupted.status.success());
    assert!(!config.exists(), "interrupted init left a config behind");
    let retried = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
        .args(args)
        .output()
        .unwrap();
    assert!(retried.status.success(), "init could not retry");
    assert!(hub::config::Config::load(&config).is_ok());
}

#[test]
fn cli_status_reports_one_json_line_without_changing_anything() {
    let hub = Hub::new("status");
    let fresh = hub.run(&["status"]);
    assert!(fresh.status.success(), "{}", text(&fresh.stderr));
    let line = text(&fresh.stdout);
    assert_eq!(line.lines().count(), 1, "{line}");
    let value: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(value["version"], env!("CARGO_PKG_VERSION"));
    assert_eq!(value["lan"], false);
    assert_eq!(value["schema_version"], serde_json::Value::Null);
    assert_eq!(value["tls_pin"], serde_json::Value::Null);
    assert_eq!(value["schema_latest"], hub::store::migrations::LATEST);
    assert!(value["running"].is_boolean());
    assert!(!hub.db().exists(), "status created the database");

    assert!(hub.run(&["migrate"]).status.success());
    add_device(&hub.db(), "phone-1");
    let migrated: serde_json::Value =
        serde_json::from_str(&text(&hub.run(&["status"]).stdout)).unwrap();
    assert_eq!(migrated["schema_version"], hub::store::migrations::LATEST);
    assert_eq!(migrated["devices_active"], 1);
}

/// P1 (review 1209): the Docker healthcheck runs `status`, which a managed config refused, so a
/// managed container was never healthy. Status now runs there and reports what answers on the port
/// and TLS only, leaving the witnessed database unopened.
#[test]
fn cli_status_runs_for_a_managed_hub_without_opening_its_database() {
    let hub = Hub::new("status-managed");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let bind = listener.local_addr().unwrap();
    let roots: Vec<_> = ["authority", "journal", "deltas"]
        .iter()
        .map(|name| {
            let dir = hub.dir.join(name);
            std::fs::create_dir_all(&dir).unwrap();
            dir
        })
        .collect();
    let config = format!(
        "bind = \"{bind}\"\ndatabase = {:?}\n[recovery]\nauthority = {:?}\njournal = {:?}\ndeltas = {:?}\n",
        hub.db(),
        roots[0],
        roots[1],
        roots[2]
    );
    std::fs::write(hub.dir.join("hub.toml"), config).unwrap();
    let status = || {
        let value = status_json(&hub);
        // The port is open, but nothing there has shown that it is the hub.
        assert_eq!(value["running"], false, "{value}");
        assert_eq!(value["state"], "no_answer", "{value}");
        // Present and null: a member left out would read as null through indexing.
        for member in ["schema_version", "devices_active"] {
            assert_eq!(
                value.get(member),
                Some(&serde_json::Value::Null),
                "{member}: {value}"
            );
        }
    };

    status();
    assert!(!hub.db().exists(), "status created the database");

    // A database that would show if it were read: an older schema, which would also make the
    // state "migrating", and three paired devices.
    let mut conn = Connection::open(hub.db()).unwrap();
    hub::store::migrations::migrate_to(&mut conn, 16).unwrap();
    drop(conn);
    for id in ["phone-1", "phone-2", "phone-3"] {
        add_device(&hub.db(), id);
    }
    let before = std::fs::read(hub.db()).unwrap();
    status();
    assert_eq!(std::fs::read(hub.db()).unwrap(), before);
    drop(listener);
}

/// Another program on the hub's port is not the hub: it cannot show the certificate phones pin.
#[test]
fn cli_status_does_not_take_another_program_on_the_port_for_the_hub() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let bind = listener.local_addr().unwrap();
    let hub = Hub::with_bind("status-foreign", &bind.to_string());
    drop(Store::open(&hub.db()).unwrap());
    let (cert, key) = hub::tls::paths_for(&hub.db());
    hub::tls::load_or_create(&cert, &key, &["127.0.0.1".to_owned()]).unwrap();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            // A web server's answer to bytes it does not understand.
            use std::io::{Read, Write};
            let Ok(mut stream) = stream else { continue };
            let _ = stream.read(&mut [0; 1024]);
            let _ = stream.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
        }
    });
    let value = status_json(&hub);
    assert_eq!(value["running"], false, "{value}");
    assert_eq!(value["state"], "port_taken", "{value}");
    assert_eq!(value["hub_url"], format!("https://{bind}"));

    let invite = hub.run(&["invite"]);
    assert!(invite.status.success(), "{}", text(&invite.stderr));
    assert!(
        text(&invite.stderr).contains("no ready hub answers"),
        "{}",
        text(&invite.stderr)
    );
}

fn pre_upgrade_snapshots(hub: &Hub) -> usize {
    std::fs::read_dir(hub.dir.join("pre-upgrade")).map_or(0, |dir| dir.count())
}

#[test]
fn cli_migrate_snapshots_an_older_database_only_when_configured() {
    for (flag, expected) in [(None, 0), (Some(false), 0), (Some(true), 1)] {
        let hub = Hub::new(&format!("pre-upgrade-{flag:?}"));
        let setting = flag.map_or(String::new(), |value| {
            format!("backup_before_upgrade = {value}\n")
        });
        let config = format!(
            "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\n{setting}",
            free_port(),
            hub.db().display()
        );
        std::fs::write(hub.dir.join("hub.toml"), config).unwrap();
        let previous = previous_schema(&hub.db());
        add_device(&hub.db(), "synthetic-phone");
        let out = hub.run(&["migrate"]);
        assert!(out.status.success(), "{}", text(&out.stderr));
        assert_eq!(pre_upgrade_snapshots(&hub), expected, "flag {flag:?}");
        if flag == Some(true) {
            let snapshot = std::fs::read_dir(hub.dir.join("pre-upgrade"))
                .unwrap()
                .next()
                .unwrap()
                .unwrap()
                .path();
            assert_eq!(schema_version(&snapshot), previous);
            let conn = Connection::open(&snapshot).unwrap();
            let integrity: String = conn
                .pragma_query_value(None, "integrity_check", |r| r.get(0))
                .unwrap();
            assert_eq!(integrity, "ok");
            let count: i64 = conn
                .query_row(
                    "SELECT count(*) FROM devices WHERE device_id = 'synthetic-phone'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(count, 1);
            drop(conn);
            let restored = Hub::new("pre-upgrade-restored");
            std::fs::copy(&snapshot, restored.db()).unwrap();
            let result = restored.run(&["migrate"]);
            assert!(result.status.success(), "{}", text(&result.stderr));
            assert_eq!(
                schema_version(&restored.db()),
                hub::store::migrations::LATEST
            );
            let conn = Connection::open(restored.db()).unwrap();
            let count: i64 = conn
                .query_row(
                    "SELECT count(*) FROM devices WHERE device_id = 'synthetic-phone'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(count, 1);
            assert!(text(&out.stderr).contains("snapshot at"));
        }
        assert_eq!(schema_version(&hub.db()), hub::store::migrations::LATEST);
        // A current database is left alone.
        assert!(hub.run(&["migrate"]).status.success());
        assert_eq!(pre_upgrade_snapshots(&hub), expected);
    }
    // A database created from nothing is not an upgrade either.
    let fresh = Hub::new("pre-upgrade-fresh");
    let config = format!(
        "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\nbackup_before_upgrade = true\n",
        free_port(),
        fresh.db().display()
    );
    std::fs::write(fresh.dir.join("hub.toml"), config).unwrap();
    assert!(fresh.run(&["migrate"]).status.success());
    assert_eq!(pre_upgrade_snapshots(&fresh), 0);
}

#[test]
fn invitation_lifetimes_default_to_an_hour_and_fifteen_minutes_for_a_qr_code() {
    assert_eq!(cli::invitation_lifetime_ms(false, None), 3_600_000);
    assert_eq!(cli::invitation_lifetime_ms(true, None), 900_000);
    assert_eq!(cli::invitation_lifetime_ms(true, Some(5)), 300_000);
    assert_eq!(cli::invitation_lifetime_ms(false, Some(1440)), 86_400_000);
}

const SAMPLE_INVITATION: &str = r#"{"hub_url":"https://192.168.100.200:8443","tls_pin":"9f2c0000000000000000000000000000000000000000000000000000000000f0d1","code":"Q2hhbmdlTWVJbkFUZXN0MDFRMmhoYm1kbFRXVkpi","expires_at":"2026-06-16T11:00:00Z"}"#;

#[test]
fn qr_drawing_fits_its_measured_width_and_is_checked_against_the_terminal() {
    let width = cli::qr_width(SAMPLE_INVITATION).unwrap();
    // A full invitation stays a small code: at most version 13 (69 modules) plus the quiet zone.
    assert!(width <= 77, "{width}");
    let plain = cli::qr_text(SAMPLE_INVITATION, false).unwrap();
    let rows: Vec<&str> = plain.lines().collect();
    assert!(rows.iter().all(|row| row.chars().count() == width));
    assert_eq!(rows.len(), width.div_ceil(2));
    assert!(!plain.contains('\x1b'));
    let ansi = cli::qr_text(SAMPLE_INVITATION, true).unwrap();
    assert!(
        ansi.lines()
            .all(|row| row.starts_with("\x1b[30;107m") && row.ends_with("\x1b[0m"))
    );

    assert!(cli::check_qr_fits(width, None).is_ok());
    assert!(cli::check_qr_fits(width, Some(width)).is_ok());
    let narrow = cli::check_qr_fits(width, Some(width - 1)).unwrap_err();
    assert!(narrow.to_string().contains("widen it"), "{narrow}");
}

/// Review blocker: the macOS shape keeps the config and the database in one directory, which
/// must come out private even when the config directory is created first under umask 022.
#[cfg(unix)]
#[test]
fn cli_init_makes_a_shared_config_and_state_directory_private_under_umask_022() {
    let hub = Hub::new("init-umask");
    let data = hub.dir.join("Library").join("Trackex Hub");
    let config = data.join("config.toml");
    let db = data.join("trackex.sqlite");
    let out = run_with_umask_022(&[
        "--config".as_ref(),
        config.as_os_str(),
        "init".as_ref(),
        "--advertise-host".as_ref(),
        "hub.local".as_ref(),
        "--database".as_ref(),
        db.as_os_str(),
    ]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(mode_of(&data), 0o700);
    assert_eq!(mode_of(&config), 0o644);
}

/// Review blocker: a database created under umask 022 is private, and the hub refuses a state
/// directory or database other users can open.
#[cfg(unix)]
#[test]
fn cli_database_is_private_and_serve_refuses_one_others_can_read() {
    let hub = Hub::new("db-private");
    let config = hub.dir.join("hub.toml");
    let out = run_with_umask_022(&["--config".as_ref(), config.as_os_str(), "migrate".as_ref()]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(mode_of(&hub.db()), 0o600);
    // Readable sidecar files a crash left are made private by the next open. The store stays open
    // for the check, because closing the last connection deletes both files. They are not empty,
    // because SQLite corrects the mode of an empty one by itself.
    let sidecars =
        ["-wal", "-shm"].map(|suffix| PathBuf::from(format!("{}{suffix}", hub.db().display())));
    for sidecar in &sidecars {
        std::fs::write(sidecar, b"left by a crash").unwrap();
        set_mode(sidecar, 0o644);
    }
    let store = Store::open(&hub.db()).unwrap();
    for sidecar in &sidecars {
        assert!(sidecar.exists(), "{} is not there", sidecar.display());
        assert_eq!(mode_of(sidecar), 0o600, "{}", sidecar.display());
    }
    drop(store);

    set_mode(&hub.db(), 0o644);
    for command in ["serve", "migrate"] {
        let refused = hub.run(&[command]);
        assert_eq!(refused.status.code(), Some(1), "{command}");
        let stderr = text(&refused.stderr);
        assert!(stderr.contains("refusing to start"), "{stderr}");
        assert!(stderr.contains("chmod 600"), "{stderr}");
    }
    set_mode(&hub.db(), 0o600);
    set_mode(&hub.dir, 0o755);
    let refused = hub.run(&["serve"]);
    assert_eq!(refused.status.code(), Some(1));
    assert!(
        text(&refused.stderr).contains("chmod 700"),
        "{}",
        text(&refused.stderr)
    );
    set_mode(&hub.dir, 0o700);
}

/// Review blocker: an IPv6 advertised host gets an IPv6 listener, a local private address is
/// bound itself rather than all interfaces, and a host name keeps an IPv4 wildcard.
#[test]
fn init_binds_the_advertised_address_or_a_wildcard_of_its_family() {
    let local = |_: std::net::IpAddr| true;
    let remote = |_: std::net::IpAddr| false;
    let bind = |host: &str, is_local: &dyn Fn(std::net::IpAddr) -> bool| {
        cli::init_bind(host, 8443, is_local).to_string()
    };
    assert_eq!(bind("192.168.1.20", &local), "192.168.1.20:8443");
    assert_eq!(bind("fd00::20", &local), "[fd00::20]:8443");
    assert_eq!(bind("fd00::20", &remote), "[::]:8443");
    assert_eq!(bind("192.168.1.20", &remote), "0.0.0.0:8443");
    assert_eq!(bind("203.0.113.7", &local), "0.0.0.0:8443");
    assert_eq!(bind("2001:db8::7", &local), "[::]:8443");
    assert_eq!(bind("hub.local", &local), "0.0.0.0:8443");
    // Every one of these writes a config that loads.
    for host in [
        "192.168.1.20",
        "fd00::20",
        "203.0.113.7",
        "2001:db8::7",
        "hub.local",
    ] {
        for is_local in [&local as &dyn Fn(std::net::IpAddr) -> bool, &remote] {
            let text = format!(
                "bind = \"{}\"\nlan = true\nadvertise_host = \"{host}\"\n",
                bind(host, is_local)
            );
            hub::config::Config::from_toml(&text).unwrap_or_else(|e| panic!("{host}: {e}"));
        }
    }
}

#[test]
fn cli_init_with_an_ipv6_loopback_host_listens_on_it() {
    let hub = Hub::new("init-v6");
    let config = hub.dir.join("v6").join("hub.toml");
    let out = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
        .arg("--config")
        .arg(&config)
        .args(["init", "--advertise-host", "::1", "--port", "9443"])
        .arg("--database")
        .arg(hub.dir.join("v6").join("hub.sqlite"))
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", text(&out.stderr));
    let loaded = hub::config::Config::load(&config).unwrap();
    assert_eq!(loaded.bind, "[::1]:9443".parse().unwrap());
    assert_eq!(loaded.hub_url(), "https://[::1]:9443");
    // A bound address needs no wildcard warning.
    assert!(cli::wildcard_warning(&loaded).is_none());
}

/// Review blocker (proxy and Docker): `serve` warns about a LAN-mode wildcard listener.
#[test]
fn serve_warns_about_a_lan_wildcard_listener_only() {
    let load = |text: &str| hub::config::Config::from_toml(text).unwrap();
    let wildcard = load("bind = \"0.0.0.0:8443\"\nlan = true\nadvertise_host = \"hub.local\"\n");
    let warning = cli::wildcard_warning(&wildcard).unwrap();
    assert!(warning.contains("proxy"), "{warning}");
    assert!(warning.contains("Docker"), "{warning}");
    assert!(cli::wildcard_warning(&load("bind = \"10.8.0.1:8443\"\n")).is_none());
    assert!(
        cli::wildcard_warning(&load(
            "bind = \"192.168.1.20:8443\"\nlan = true\nadvertise_host = \"192.168.1.20\"\n"
        ))
        .is_none()
    );
}

#[test]
fn cli_init_strips_a_trailing_dot_from_the_advertised_host() {
    let parsed = parse(&["init", "--advertise-host", "hub.local."]).unwrap();
    assert!(
        matches!(&parsed.command, Cmd::Init { advertise_host: Some(host), .. } if host == "hub.local"),
        "{parsed:?}"
    );
}

/// Review medium: a restart loop of failed upgrades keeps at most three snapshots.
#[test]
fn cli_pre_upgrade_keeps_at_most_three_snapshots() {
    let hub = Hub::new("pre-upgrade-keep");
    let config = format!(
        "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\nbackup_before_upgrade = true\n",
        free_port(),
        hub.db().display()
    );
    std::fs::write(hub.dir.join("hub.toml"), config).unwrap();
    let dir = hub.dir.join("pre-upgrade");
    std::fs::create_dir_all(&dir).unwrap();
    for stamp in [
        "20260101T000000Z",
        "20260102T000000Z",
        "20260103T000000Z",
        "20260104T000000Z",
    ] {
        std::fs::write(dir.join(format!("trackex-{stamp}.sqlite")), b"old").unwrap();
    }
    previous_schema(&hub.db());
    let out = hub.run(&["migrate"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    let mut names: Vec<String> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    assert_eq!(names.len(), cli::PRE_UPGRADE_KEPT, "{names:?}");
    assert_eq!(names[0], "trackex-20260103T000000Z.sqlite");
    assert_eq!(names[1], "trackex-20260104T000000Z.sqlite");
    assert_ne!(std::fs::read(dir.join(&names[2])).unwrap(), b"old");
}

/// F-155: an upgrade that commits some steps and then keeps failing never loses the one snapshot at
/// the schema it started from; once it succeeds, the usual number is kept.
#[test]
fn cli_failed_upgrades_keep_the_snapshot_at_the_first_schema() {
    let hub = Hub::new("pre-upgrade-failing");
    let config = format!(
        "bind = \"127.0.0.1:{}\"\ndatabase = \"{}\"\nbackup_before_upgrade = true\n",
        free_port(),
        hub.db().display()
    );
    std::fs::write(hub.dir.join("hub.toml"), config).unwrap();
    {
        let mut old = Connection::open(hub.db()).unwrap();
        hub::store::migrations::migrate_to(&mut old, 10).unwrap();
        // Migration 12 cannot create its table, so every start commits 11 and then fails.
        old.execute_batch("CREATE TABLE watch_privacy_gap (x)")
            .unwrap();
    }
    set_mode(&hub.db(), 0o600);
    let versions = || {
        let mut versions: Vec<u32> = std::fs::read_dir(hub.dir.join("pre-upgrade"))
            .unwrap()
            .map(|entry| schema_version(&entry.unwrap().path()))
            .collect();
        versions.sort_unstable();
        versions
    };
    for _ in 0..5 {
        let out = hub.run(&["migrate"]);
        assert_eq!(out.status.code(), Some(1), "{}", text(&out.stderr));
        assert_eq!(schema_version(&hub.db()), 11);
        // Snapshot names have a resolution of one second.
        std::thread::sleep(std::time::Duration::from_millis(1100));
    }
    assert_eq!(versions(), [10, 11, 11]);

    Connection::open(hub.db())
        .unwrap()
        .execute_batch("DROP TABLE watch_privacy_gap")
        .unwrap();
    let out = hub.run(&["migrate"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(versions(), [10, 11, 11]);
}

/// F-214: `init` writes an absolute database path whatever it is given, and a config with a
/// relative one is refused instead of naming a new database in every directory.
#[test]
fn cli_init_makes_the_database_path_absolute() {
    let hub = Hub::new("init-relative");
    let config = hub.dir.join("relative.toml");
    let out = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
        .current_dir(&hub.dir)
        .arg("--config")
        .arg(&config)
        .args(["init", "--advertise-host", "127.0.0.1"])
        .args(["--database", "own.sqlite"])
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", text(&out.stderr));
    let database = hub::config::Config::load(&config).unwrap().database;
    assert!(database.is_absolute(), "{database:?}");
    assert_eq!(
        database.parent().unwrap().canonicalize().unwrap(),
        hub.dir.canonicalize().unwrap()
    );

    std::fs::write(
        &config,
        "bind = \"127.0.0.1:8443\"\ndatabase = \"own.sqlite\"\n",
    )
    .unwrap();
    let error = hub::config::Config::load(&config).unwrap_err().to_string();
    assert!(error.contains("own.sqlite"), "{error}");
}

/// Runs `status` and parses its one JSON line.
fn status_json(hub: &Hub) -> serde_json::Value {
    let out = hub.run(&["status"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    serde_json::from_str(text(&out.stdout).trim()).unwrap()
}

#[test]
fn status_is_not_ready_while_serve_migrates_and_a_stop_there_reopens() {
    let hub = Hub::new("status-migrating");
    // A database one step behind, with its write lock held elsewhere: `serve` binds its port,
    // then waits for the lock in the migration, which is the window the issue describes.
    let mut old = Connection::open(hub.db()).unwrap();
    old.pragma_update(None, "journal_mode", "WAL").unwrap();
    hub::store::migrations::migrate_to(&mut old, 16).unwrap();
    // Private like a real hub's file, whatever the test process's umask.
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(hub.db(), std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    old.execute_batch("BEGIN IMMEDIATE").unwrap();

    // Declared after `old`, so a failed assertion stops `serve` before the lock is let go.
    let mut serve = ServeChild::spawn(
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(hub.dir.join("hub.toml"))
            .arg("serve")
            .stderr(std::fs::File::create(hub.dir.join("serve.err")).unwrap()),
    );
    // The write lock stays held until status has seen `migrating`; serve waits for it.
    let mut seen = None;
    for _ in 0..600 {
        let status = status_json(&hub);
        if status["state"] != "stopped" && status["running"] != serde_json::Value::Null {
            seen = Some(status);
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    let seen = seen.unwrap_or_else(|| {
        panic!(
            "status never saw the listener: {}",
            std::fs::read_to_string(hub.dir.join("serve.err")).unwrap_or_default()
        )
    });
    assert_eq!(seen["running"], false, "{seen}");
    assert_eq!(seen["state"], "migrating", "{seen}");
    assert_eq!(seen["schema_version"], 16, "{seen}");

    // Stopped mid-migration: still at 16, reported as stopped, and a reopen finishes the job.
    serve.stop().unwrap();
    old.execute_batch("ROLLBACK").unwrap();
    drop(old);
    let stopped = status_json(&hub);
    assert_eq!(stopped["running"], false, "{stopped}");
    assert_eq!(stopped["state"], "stopped", "{stopped}");
    assert_eq!(stopped["schema_version"], 16, "{stopped}");
    let store = Store::open(&hub.db()).unwrap();
    assert_eq!(
        hub::store::migrations::version(store.conn()).unwrap(),
        hub::store::migrations::LATEST
    );
}

#[test]
fn status_says_running_only_while_the_hub_itself_answers() {
    let hub = Hub::new("status-ready");
    let mut serving = hub.spawn_serve_until("listening on");
    let ready = status_json(&hub);
    let _ = serving.stop();
    assert_eq!(ready["running"], true, "{ready}");
    assert_eq!(ready["state"], "running", "{ready}");
    let stopped = status_json(&hub);
    assert_eq!(stopped["running"], false, "{stopped}");
    assert_eq!(stopped["state"], "stopped", "{stopped}");
}

/// A status check that fails while `serve` runs unwinds past the explicit stop: the process, its
/// listener and its hold on the database must all go with it.
#[cfg(unix)]
#[test]
fn a_failed_status_check_leaves_no_serve_child_or_listener() {
    let address = std::net::SocketAddr::from(([127, 0, 0, 1], free_port()));
    let hub = Hub::with_bind("status-unwind", &address.to_string());
    let mut pid = None;
    let failed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let serving = hub.spawn_serve_until("listening on");
        pid = Some(libc::pid_t::try_from(serving.id()).unwrap());
        assert!(
            std::net::TcpListener::bind(address).is_err(),
            "serve does not hold its port"
        );
        // `status` now exits with an error, which fails the assertion in `status_json`.
        std::fs::write(hub.dir.join("hub.toml"), "not toml [").unwrap();
        status_json(&hub);
    }));
    assert!(failed.is_err(), "the status check did not fail");
    let pid = pid.expect("serve did not start");
    // SAFETY: with WNOHANG and a null status pointer the call only asks about this child.
    let waited = unsafe { libc::waitpid(pid, std::ptr::null_mut(), libc::WNOHANG) };
    // No such child: it was killed and already waited for.
    assert_eq!(waited, -1, "the serve child was left behind");
    assert!(
        std::net::TcpListener::bind(address).is_ok(),
        "the listener is still open"
    );
    assert!(hub::cli::lock_database(&hub.db()).is_ok());
}

/// Under launchd the hub's stderr is a plain file that nobody dates or limits: `serve` puts the time
/// before each line, its last error included, and starts the file afresh above the limit.
#[cfg(target_os = "linux")]
#[test]
fn serve_dates_and_limits_a_log_kept_in_a_plain_file() {
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let hub = Hub::with_bind("log-file", &taken.local_addr().unwrap().to_string());
    let log = hub.dir.join("hub.err.log");
    let old = vec![b'x'; usize::try_from(cli::LOG_LIMIT).unwrap() + 1];
    let serve = || {
        let stderr = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&log)
            .unwrap();
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(hub.dir.join("hub.toml"))
            .arg("serve")
            .stderr(stderr)
            .status()
            .unwrap()
    };
    std::fs::write(&log, &old).unwrap();
    assert_eq!(serve().code(), Some(1));
    assert_eq!(serve().code(), Some(1));

    let previous = hub.dir.join("hub.err.log.1");
    assert_eq!(
        std::fs::metadata(&previous).unwrap().len(),
        old.len() as u64
    );
    let written = std::fs::read_to_string(&log).unwrap();
    assert_eq!(written.matches("cannot bind").count(), 2, "{written}");
    for line in written.lines() {
        let (time, message) = line.split_once(' ').unwrap();
        assert!(
            time.len() == 20 && time.starts_with("20") && time.ends_with('Z'),
            "{line}"
        );
        assert!(message.starts_with("trackex-hub: "), "{line}");
    }
}

/// A lost certificate of a hub with a paired phone is not replaced in silence, the key that is left
/// stays, and the owner can accept a new identity in so many words.
#[test]
fn serve_refuses_a_lost_certificate_once_a_phone_is_paired() {
    let hub = Hub::new("lost-certificate");
    let (cert, key) = hub::tls::paths_for(&hub.db());
    let mut first = hub.spawn_serve_until("made a new certificate");
    let _ = first.stop();
    let old_key = std::fs::read(&key).unwrap();
    std::fs::remove_file(&cert).unwrap();

    drop(Store::open(&hub.db()).unwrap());
    add_device(&hub.db(), "phone-1");
    let refused = hub.run(&["serve"]);
    assert_eq!(refused.status.code(), Some(1));
    let stderr = text(&refused.stderr);
    assert!(stderr.contains(hub::tls::CERT_FILE), "{stderr}");
    assert!(stderr.contains("new-identity --yes"), "{stderr}");
    assert!(!cert.exists());
    assert_eq!(std::fs::read(&key).unwrap(), old_key);

    let accepted = hub.run(&["new-identity", "--yes"]);
    assert!(accepted.status.success(), "{}", text(&accepted.stderr));
    let pin = hub::tls::load(&cert, &key).unwrap().pin();
    assert!(text(&accepted.stdout).contains(&cli::fingerprint(&pin)));
    let aside = hub.dir.join(format!("{}.old-1", hub::tls::KEY_FILE));
    assert_eq!(std::fs::read(aside).unwrap(), old_key);
    let mut serving = hub.spawn_serve_until("listening on");
    let _ = serving.stop();

    // With both files there is nothing to accept.
    let again = hub.run(&["new-identity", "--yes"]);
    assert_eq!(again.status.code(), Some(1));
    assert_eq!(hub::tls::load(&cert, &key).unwrap().pin(), pin);
}

/// `new-identity` run as root (the Debian package) leaves nothing that the hub's own user cannot open:
/// `serve` needs the certificate, the key and the lock that guards them.
#[cfg(unix)]
#[test]
fn new_identity_as_root_leaves_every_file_to_the_hubs_user() {
    use std::os::unix::fs::{MetadataExt, chown};
    const HUB_USER: u32 = 65_534;

    let hub = Hub::new("identity-owner");
    drop(Store::open(&hub.db()).unwrap());
    add_device(&hub.db(), "phone-1");
    // Only root can give files away; anybody else has nothing to hand over.
    if chown(&hub.dir, Some(HUB_USER), Some(HUB_USER)).is_err() {
        return;
    }
    for entry in std::fs::read_dir(&hub.dir).unwrap() {
        chown(entry.unwrap().path(), Some(HUB_USER), Some(HUB_USER)).unwrap();
    }

    // The database came back from a backup without the certificate and its key.
    let accepted = hub.run(&["new-identity", "--yes"]);
    assert!(accepted.status.success(), "{}", text(&accepted.stderr));
    for entry in std::fs::read_dir(&hub.dir).unwrap() {
        let path = entry.unwrap().path();
        let owner = std::fs::metadata(&path).unwrap().uid();
        assert_eq!(owner, HUB_USER, "{} is not the hub's", path.display());
    }
}
