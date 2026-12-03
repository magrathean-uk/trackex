#![cfg(unix)]
use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use hub::{
    api::{ApiState, recovery_gate::RecoveryGate},
    auth::token,
    cli,
    config::RecoveryConfig,
    recovery::{logical_digest, witness::Witness},
    store::{
        migrations,
        points::{NewPoint, Source, insert_point},
    },
};
use rusqlite::Connection;
use std::{
    ffi::OsString,
    fs,
    net::TcpListener,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::Arc,
};
use tower::ServiceExt;

struct Fixture {
    root: PathBuf,
    db: PathBuf,
    base: PathBuf,
    config: PathBuf,
    bind: std::net::SocketAddr,
    recovery: RecoveryConfig,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("trackex-existing-{}", token::new_uuid()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        let dirs = ["authority", "journal", "deltas", "output"].map(|n| {
            let p = root.join(n);
            fs::DirBuilder::new().mode(0o700).create(&p).unwrap();
            p
        });
        let db = dirs[1].join("db.sqlite");
        let mut conn = Connection::open(&db).unwrap();
        fs::set_permissions(&db, fs::Permissions::from_mode(0o600)).unwrap();
        migrations::migrate(&mut conn).unwrap();
        insert_point(&conn, &point(100)).unwrap();
        conn.execute("INSERT INTO deleted_keys VALUES ('phone', 3, 'phone')", [])
            .unwrap();
        conn.execute("INSERT INTO devices VALUES ('phone', 'Phone', ?1, 1, 9999999999999, 9999999999999, NULL, NULL, NULL)", [token::sha256(b"known_bearer_0123456789_0123456789_01234567")]).unwrap();
        drop(conn);
        let base = root.join("baseline.sqlite");
        fs::copy(&db, &base).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let bind = listener.local_addr().unwrap();
        drop(listener);
        let config = root.join("config.toml");
        fs::write(&config, format!("bind = '{bind}'\ndatabase = {db:?}\n[recovery]\nauthority = {:?}\njournal = {:?}\ndeltas = {:?}\n", dirs[0], dirs[1], dirs[2])).unwrap();
        Self {
            root,
            db,
            base,
            config,
            bind,
            recovery: RecoveryConfig {
                authority: dirs[0].clone(),
                journal: dirs[1].clone(),
                deltas: dirs[2].clone(),
            },
        }
    }
    fn run(&self, args: &[&Path]) -> Result<(), cli::CliError> {
        let mut a = vec![
            OsString::from("--config"),
            self.config.as_os_str().to_owned(),
            OsString::from("recovery"),
        ];
        a.extend(args.iter().map(|p| p.as_os_str().to_owned()));
        cli::run(&cli::parse(a).unwrap())
    }
    fn enrol(&self) -> Result<(), cli::CliError> {
        self.run(&[Path::new("enrol"), Path::new("--existing"), &self.base])
    }
}
fn point(ts_ms: i64) -> NewPoint {
    NewPoint {
        device_id: "phone".into(),
        ts_ms,
        utc_offset_min: 0,
        lat: 1.,
        lon: 2.,
        altitude: None,
        horizontal_accuracy: 1.,
        speed: 0.,
        course: 0.,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

#[test]
fn existing_history_snapshot_stage_activate() {
    let f = Fixture::new();
    let before = logical_digest(&Connection::open(&f.db).unwrap()).unwrap();
    f.enrol().unwrap();
    let out = f.root.join("output");
    f.run(&[Path::new("snapshot"), &out, Path::new("base")])
        .unwrap();
    f.run(&[
        Path::new("stage"),
        &out.join("base"),
        &out,
        Path::new("stage"),
    ])
    .unwrap();
    f.run(&[Path::new("activate"), &out.join("stage/staged.sqlite")])
        .unwrap();
    f.run(&[Path::new("status")]).unwrap();
    assert_eq!(
        logical_digest(&Connection::open(&f.db).unwrap()).unwrap(),
        before
    );
}
#[test]
fn refuses_invalid_or_interrupted_enrolment() {
    for file in ["authority/authority.json", "journal/journal.json"] {
        let f = Fixture::new();
        fs::write(f.root.join(file), b"interrupted").unwrap();
        let e = f.enrol().unwrap_err().to_string();
        assert!(
            e.contains("existing authority or journal requires an explicit restore"),
            "{e}"
        );
    }
    let f = Fixture::new();
    Connection::open(&f.base)
        .unwrap()
        .execute("UPDATE points SET lat = 3.0", [])
        .unwrap();
    assert!(f.enrol().is_err());
    assert!(!f.recovery.authority.join("authority.json").exists());
    let f = Fixture::new();
    fs::remove_file(&f.base).unwrap();
    assert!(f.enrol().is_err());
    let f = Fixture::new();
    fs::write(&f.base, b"corrupt").unwrap();
    assert!(f.enrol().is_err());
    let f = Fixture::new();
    Connection::open(&f.db)
        .unwrap()
        .execute_batch("PRAGMA user_version=1")
        .unwrap();
    assert!(f.enrol().is_err());
    let f = Fixture::new();
    f.enrol().unwrap();
    assert!(f.enrol().is_err());
    let f = Fixture::new();
    let _guard = cli::lock_database(&f.db).unwrap();
    assert!(f.enrol().is_err());
    let f = Fixture::new();
    let _listener = TcpListener::bind(f.bind).unwrap();
    assert!(f.enrol().is_err());
}

#[test]
fn interrupted_after_authority_write_is_not_retried() {
    let f = Fixture::new();
    f.enrol().unwrap();
    let authority_path = f.recovery.authority.join("authority.json");
    let mut authority: serde_json::Value =
        serde_json::from_slice(&fs::read(&authority_path).unwrap()).unwrap();
    authority["enrolling"] = true.into();
    fs::write(&authority_path, serde_json::to_vec(&authority).unwrap()).unwrap();
    fs::remove_file(f.recovery.journal.join("journal.json")).unwrap();
    Connection::open(&f.db)
        .unwrap()
        .execute("DELETE FROM recovery_state", [])
        .unwrap();
    let error = f.enrol().unwrap_err().to_string();
    assert!(
        error.contains("existing authority or journal requires an explicit restore"),
        "{error}"
    );
    assert!(!f.recovery.journal.join("journal.json").exists());
    assert_eq!(
        fs::read(&authority_path).unwrap(),
        serde_json::to_vec(&authority).unwrap()
    );
}
#[tokio::test]
async fn prepaired_device_uploads_under_managed_admission() {
    let f = Fixture::new();
    f.enrol().unwrap();
    let mut conn = Connection::open(&f.db).unwrap();
    let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    let head = witness.read(&mut conn).unwrap();
    drop(witness);
    drop(conn);
    let app = hub::api::managed_router(
        ApiState::with_clock(f.db.clone(), Arc::new(|| 1_781_434_800_000)),
        RecoveryGate::new(f.db.clone(), f.recovery.clone()),
    );
    let request=Request::builder().method("POST").uri("/v1/ingest/overland").header("Authorization", "Bearer known_bearer_0123456789_0123456789_01234567").header("Trackex-Recovery", "1").header("Trackex-Recovery-Id", head.identity.clone()).header("Trackex-Restore-Generation", "0").header("Trackex-Operation-Id", "existing-input-1").body(Body::from(r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1276,51.5072]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone"}}]}"#)).unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let request = Request::builder()
        .method("DELETE")
        .uri("/v1/days/2026-06-14")
        .header(
            "Authorization",
            "Bearer known_bearer_0123456789_0123456789_01234567",
        )
        .header("Trackex-Recovery", "1")
        .header("Trackex-Recovery-Id", head.identity)
        .header("Trackex-Restore-Generation", "0")
        .header("Trackex-History-Revision", "0")
        .header("Trackex-Operation-Id", "existing-delete-1")
        .header("Content-Type", "application/json")
        .body(Body::from(r#"{"own_operations":["existing-input-1"]}"#))
        .unwrap();
    let response = app.oneshot(request).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let mut conn = Connection::open(&f.db).unwrap();
    let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    assert_eq!(witness.read(&mut conn).unwrap().revision, 2);
}
