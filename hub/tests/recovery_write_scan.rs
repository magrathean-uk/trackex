//! A managed write derives its digest incrementally in every non-test build, debug included: the
//! full cross-check scan is confined to the crate's unit tests (FIX-DEC-HUB-M1-R2). This binary
//! holds a single test so the process-wide scan counter is not shared with parallel tests.

use std::path::Path;
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::{ApiState, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::{full_scan_count, witness::Witness};
use hub::store::{Store, invitations};
use rusqlite::Connection;
use serde_json::{Value, json};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;
const POINT: &str = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1276,51.5072]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-scan"}}]}"#;

fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

async fn send(
    app: &axum::Router,
    method: &str,
    path: &str,
    headers: &[(&str, String)],
    body: &str,
) -> (StatusCode, axum::http::HeaderMap, Value) {
    let mut request = Request::builder().method(method).uri(path);
    for (name, value) in headers {
        request = request.header(*name, value);
    }
    let response = app
        .clone()
        .oneshot(request.body(Body::from(body.to_owned())).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let bytes = axum::body::to_bytes(response.into_body(), 1_048_576)
        .await
        .unwrap();
    let json = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap()
    };
    (status, headers, json)
}

#[tokio::test]
async fn a_managed_ingest_runs_no_full_history_scan() {
    let dir = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-write-scan-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    private_dir(&dir);
    let recovery = RecoveryConfig {
        authority: dir.join("authority"),
        journal: dir.join("journal"),
        deltas: dir.join("deltas"),
    };
    for root in [&recovery.authority, &recovery.journal, &recovery.deltas] {
        private_dir(root);
    }
    let database = recovery.journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    Witness::lock(&recovery.authority, &recovery.journal, &conn)
        .unwrap()
        .enrol_fresh(&mut conn, true)
        .unwrap();
    let invitation = token::new_secret();
    invitations::insert_invitation(
        &conn,
        &token::sha256(invitation.as_bytes()),
        NOW,
        NOW + 3_600_000,
    )
    .unwrap();
    drop(conn);

    let app = hub::api::managed_router(
        ApiState::with_clock(database.clone(), Arc::new(|| NOW)),
        RecoveryGate::new(database.clone(), recovery),
    );
    let (status, headers, body) = send(
        &app,
        "POST",
        "/v1/pair",
        &[("Trackex-Recovery", "1".to_owned())],
        &json!({ "code": invitation, "device_name": "scan client" }).to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let value = |name: &str| headers.get(name).unwrap().to_str().unwrap().to_owned();
    let auth = vec![
        (
            "Authorization",
            format!("Bearer {}", body["token"].as_str().unwrap()),
        ),
        ("Trackex-Recovery", "1".to_owned()),
        ("Trackex-Recovery-Id", value("Trackex-Recovery-Id")),
        (
            "Trackex-Restore-Generation",
            value("Trackex-Restore-Generation"),
        ),
    ];

    let before = full_scan_count();
    for (index, operation) in ["scan-input-1", "scan-input-2"].into_iter().enumerate() {
        let mut headers = auth.clone();
        headers.push(("Trackex-Operation-Id", operation.to_owned()));
        let payload = POINT.replace("11:00:00Z", &format!("11:0{index}:30Z"));
        let (status, _, body) = send(&app, "POST", "/v1/ingest/overland", &headers, &payload).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    assert_eq!(
        full_scan_count(),
        before,
        "a managed write rescanned the history"
    );
    drop(app);
    std::fs::remove_dir_all(&dir).unwrap();
}
