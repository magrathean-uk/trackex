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

impl Hub {
    /// A scratch hub whose config binds `bind`.
    fn with_bind(tag: &str, bind: &str) -> Self {
        let hub = Self::new(tag);
        let config = format!("bind = \"{bind}\"\ndatabase = \"{}\"\n", hub.db().display());
        std::fs::write(hub.dir.join("hub.toml"), config).unwrap();
        hub
    }

    /// Starts `serve` and waits (up to 30 s) for a stderr line containing `wanted`.
    fn spawn_serve_until(&self, wanted: &str) -> std::process::Child {
        use std::io::{BufRead, BufReader};
        let mut child = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(self.dir.join("hub.toml"))
            .arg("serve")
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let stderr = child.stderr.take().unwrap();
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
                Err(_) => {
                    let _ = child.kill();
                    panic!("serve never printed {wanted:?}: {:?}", child.wait());
                }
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
    previous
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
    let _ = serving.kill();
    let _ = serving.wait();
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
    let _ = serving.kill();
    let _ = serving.wait();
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
    let _ = waiting.kill();
    let _ = waiting.wait();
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
