//! What a managed hub writes to its log for requests its recovery gate refuses, and how `/readyz`
//! reuses a proof. Only a synthetic local database is used.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use axum::http::Request;
use hub::api::{ApiState, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::witness::Witness;
use hub::store::Store;
use rusqlite::Connection;
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;

fn set_mode(path: &Path, mode: u32) {
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
}

/// An enrolled, empty managed history: its directory, database and recovery roots.
fn fixture(tag: &str) -> (PathBuf, PathBuf, RecoveryConfig) {
    let dir = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-managed-log-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    set_mode(&dir, 0o700);
    let recovery = RecoveryConfig {
        authority: dir.join("authority"),
        journal: dir.join("journal"),
        deltas: dir.join("deltas"),
    };
    for root in [&recovery.authority, &recovery.journal, &recovery.deltas] {
        std::fs::create_dir_all(root).unwrap();
        set_mode(root, 0o700);
    }
    let database = recovery.journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&recovery.authority, &recovery.journal, &conn).unwrap();
    witness.enrol_fresh(&mut conn, true).unwrap();
    (dir, database, recovery)
}

/// The requests of the test below, made in a process of their own so its log can be read.
async fn refused_requests() {
    let (dir, database, recovery) = fixture("requests");
    let gate = RecoveryGate::new(database.clone(), recovery.clone());
    let app = hub::api::managed_router(
        ApiState::with_clock(database, Arc::new(|| NOW)),
        gate.clone(),
    );
    let send = async |method: &str, path: &str, body: String| {
        let request = Request::builder()
            .method(method)
            .uri(path)
            .header("Trackex-Recovery", "1")
            .header("Authorization", format!("Bearer {}", token::new_secret()))
            .body(Body::from(body))
            .unwrap();
        app.clone()
            .oneshot(request)
            .await
            .unwrap()
            .status()
            .as_u16()
    };
    assert_eq!(send("GET", "/v1/days", String::new()).await, 401);
    for want in [401, 401, 401, 401, 401, 429] {
        let body = format!(
            r#"{{"code":"{}","device_name":"synthetic client"}}"#,
            token::new_secret()
        );
        assert_eq!(send("POST", "/v1/pair", body).await, want);
    }
    set_mode(&recovery.authority, 0o755);
    for _ in 0..3 {
        assert_eq!(send("GET", "/v1/tracks", String::new()).await, 503);
    }
    set_mode(&recovery.authority, 0o700);
    assert!(gate.ready().await);
    // A pairing alone meets the next hold and says why. A revision that is not finished may be
    // another request's own, so it is not called a hold.
    let pair = || {
        format!(
            r#"{{"code":"{}","device_name":"client"}}"#,
            token::new_secret()
        )
    };
    set_mode(&recovery.authority, 0o755);
    assert_eq!(send("POST", "/v1/pair", pair()).await, 503);
    set_mode(&recovery.authority, 0o700);
    let file = recovery.authority.join("authority.json");
    let settled = std::fs::read(&file).unwrap();
    let mut unfinished: serde_json::Value = serde_json::from_slice(&settled).unwrap();
    unfinished["pending"] = serde_json::json!({});
    std::fs::write(&file, unfinished.to_string()).unwrap();
    assert_eq!(send("POST", "/v1/pair", pair()).await, 503);
    std::fs::remove_dir_all(&dir).unwrap();
}

/// F-134 and F-093: every refusal has its one request line, and the reason for a hold is logged once
/// when it begins and its end once.
#[tokio::test]
async fn managed_refusals_and_holds_are_logged() {
    const CHILD: &str = "TRACKEX_TEST_MANAGED_LOG";
    if std::env::var_os(CHILD).is_some() {
        refused_requests().await;
        return;
    }
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "managed_refusals_and_holds_are_logged"])
        .env(CHILD, "1")
        .output()
        .unwrap();
    let log = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success(),
        "{}\n{log}",
        String::from_utf8_lossy(&out.stdout)
    );
    let lines = |start: &str| log.lines().filter(|line| line.starts_with(start)).count();
    let request = "trackex-hub: request";
    for (route, count) in [
        ("GET /v1/days 401 code=unauthorized", 1),
        ("POST /v1/pair 401 code=invitation_invalid", 5),
        ("POST /v1/pair 429 code=too_many_attempts", 1),
        ("GET /v1/tracks 503 code=history_unavailable", 3),
        ("POST /v1/pair 503 code=history_unavailable", 2),
    ] {
        assert_eq!(
            lines(&format!("{request} {route} ")),
            count,
            "{route}\n{log}"
        );
    }
    assert_eq!(lines(request), 12, "{log}");
    assert_eq!(
        lines("trackex-hub: history held: recovery root must be canonical and private"),
        2,
        "{log}"
    );
    assert_eq!(lines("trackex-hub: history held"), 2, "{log}");
    assert_eq!(lines("trackex-hub: history proved again"), 1, "{log}");
}

/// F-060: readiness checks share one result for a few seconds, and a new hold shows after that.
#[tokio::test(flavor = "multi_thread")]
async fn readiness_reuses_its_last_result_for_a_few_seconds_only() {
    let (dir, database, recovery) = fixture("readiness");
    let gate = RecoveryGate::new(database, recovery.clone());
    assert!(gate.ready().await);
    set_mode(&recovery.authority, 0o755);
    assert!(gate.ready().await, "a second check ran its own proof");
    tokio::time::sleep(Duration::from_millis(5_500)).await;
    assert!(!gate.ready().await, "the hold was not reported");
    set_mode(&recovery.authority, 0o700);
    std::fs::remove_dir_all(&dir).unwrap();
}
