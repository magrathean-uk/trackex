//! Managed HTTP admission and receipt round trips use only a synthetic local database.
#![cfg(unix)]

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicI64, Ordering};
use std::time::Duration;

use axum::body::Body;
use axum::http::{HeaderMap, HeaderName, HeaderValue, Request, StatusCode};
use hub::api::{ApiState, Clock, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::witness::Witness;
use hub::store::{Store, invitations};
use rusqlite::Connection;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;

struct Fixture {
    dir: PathBuf,
    database: PathBuf,
    recovery: RecoveryConfig,
    old_invitation: String,
    fresh_invitation: String,
}

fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;

    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

fn fixture(tag: &str) -> Fixture {
    let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "trackex-recovery-http-{tag}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    private_dir(&dir);
    let authority = dir.join("authority");
    let journal = dir.join("journal");
    let deltas = dir.join("deltas");
    private_dir(&authority);
    private_dir(&journal);
    private_dir(&deltas);
    let database = journal.join("history.sqlite");

    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &conn).unwrap();
    witness.enrol_fresh(&mut conn, true).unwrap();
    drop(witness);

    let old_invitation = token::new_secret();
    let fresh_invitation = token::new_secret();
    invitations::insert_invitation(
        &conn,
        &token::sha256(old_invitation.as_bytes()),
        NOW,
        NOW + 3_600_000,
    )
    .unwrap();
    invitations::insert_invitation(
        &conn,
        &token::sha256(fresh_invitation.as_bytes()),
        NOW,
        NOW + 3_600_000,
    )
    .unwrap();
    drop(conn);

    Fixture {
        dir,
        database,
        recovery: RecoveryConfig {
            authority: authority.canonicalize().unwrap(),
            journal: journal.canonicalize().unwrap(),
            deltas: deltas.canonicalize().unwrap(),
        },
        old_invitation,
        fresh_invitation,
    }
}

fn app(fixture: &Fixture) -> axum::Router {
    app_at(fixture, Arc::new(|| NOW))
}

fn app_at(fixture: &Fixture, clock: Clock) -> axum::Router {
    hub::api::managed_router(
        ApiState::with_clock(fixture.database.clone(), clock),
        RecoveryGate::new(fixture.database.clone(), fixture.recovery.clone()),
    )
}

fn headers(values: &[(&str, &str)]) -> HeaderMap {
    let mut headers = HeaderMap::new();
    for (name, value) in values {
        headers.insert(
            HeaderName::from_bytes(name.as_bytes()).unwrap(),
            HeaderValue::from_str(value).unwrap(),
        );
    }
    headers
}

async fn send(
    app: &axum::Router,
    method: &str,
    path: &str,
    request_headers: HeaderMap,
    body: &str,
) -> (StatusCode, HeaderMap, Value) {
    let mut request = Request::builder()
        .method(method)
        .uri(path)
        .body(Body::from(body.to_owned()))
        .unwrap();
    *request.headers_mut() = request_headers;
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let response_headers = response.headers().clone();
    let bytes = axum::body::to_bytes(response.into_body(), 1_048_576)
        .await
        .unwrap();
    let json = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap()
    };
    (status, response_headers, json)
}

async fn pair(app: &axum::Router, invitation: &str) -> (String, String, String) {
    let (status, response_headers, body) = send(
        app,
        "POST",
        "/v1/pair",
        headers(&[("Trackex-Recovery", "1")]),
        &json!({ "code": invitation, "device_name": "synthetic client" }).to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let identity = response_headers
        .get("Trackex-Recovery-Id")
        .unwrap()
        .to_str()
        .unwrap()
        .to_owned();
    let generation = response_headers
        .get("Trackex-Restore-Generation")
        .unwrap()
        .to_str()
        .unwrap()
        .to_owned();
    (
        body["token"].as_str().unwrap().to_owned(),
        identity,
        generation,
    )
}

fn aware_headers(bearer: &str, identity: &str, generation: &str) -> HeaderMap {
    headers(&[
        ("Authorization", &format!("Bearer {bearer}")),
        ("Trackex-Recovery", "1"),
        ("Trackex-Recovery-Id", identity),
        ("Trackex-Restore-Generation", generation),
    ])
}

fn checkpoint(database: &Path) {
    let conn = Connection::open(database).unwrap();
    let (busy, _, _): (i64, i64, i64) = conn
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .unwrap();
    assert_eq!(busy, 0);
}

fn drop_sidecars(database: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut path = database.as_os_str().to_owned();
        path.push(suffix);
        let _ = std::fs::remove_file(path);
    }
}

#[tokio::test]
async fn stale_copy_holds_existing_history_and_fresh_pairing_before_auth_or_store() {
    let fixture = fixture("stale-copy");
    let initial_app = app(&fixture);
    let (bearer, identity, generation) = pair(&initial_app, &fixture.old_invitation).await;
    drop(initial_app);

    checkpoint(&fixture.database);
    let stale = fixture.dir.join("stale.sqlite");
    std::fs::copy(&fixture.database, &stale).unwrap();
    let mut conn = Connection::open(&fixture.database).unwrap();
    let mut witness = Witness::lock(
        &fixture.recovery.authority,
        &fixture.recovery.journal,
        &conn,
    )
    .unwrap();
    let receipt = witness
        .delete_day(&mut conn, "advance-frontier", "2026-06-14")
        .unwrap();
    assert_eq!(receipt.revision, 1);
    drop(witness);
    drop(conn);
    checkpoint(&fixture.database);

    drop_sidecars(&fixture.database);
    std::fs::remove_file(&fixture.database).unwrap();
    std::fs::copy(&stale, &fixture.database).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&fixture.database, std::fs::Permissions::from_mode(0o600)).unwrap();

    let stale_app = app(&fixture);
    let existing_headers = aware_headers(&bearer, &identity, &generation);
    let (status, response_headers, body) = send(
        &stale_app,
        "GET",
        "/v1/history/status",
        existing_headers,
        "",
    )
    .await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    assert_eq!(body["error"]["code"], "history_unavailable");
    assert_eq!(response_headers.get("cache-control").unwrap(), "no-store");
    assert!(response_headers.get("ETag").is_none());
    assert!(response_headers.get("Trackex-History-Revision").is_none());

    let (status, _, body) = send(
        &stale_app,
        "POST",
        "/v1/pair",
        headers(&[("Trackex-Recovery", "1")]),
        &json!({ "code": fixture.fresh_invitation, "device_name": "fresh client" }).to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    assert_eq!(body["error"]["code"], "history_unavailable");
    assert!(body.get("token").is_none());
    let (status, _, body) = send(
        &stale_app,
        "POST",
        "/v1/device/rotate",
        aware_headers(&bearer, &identity, &generation),
        "",
    )
    .await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    drop(stale_app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

#[tokio::test]
async fn verified_generation_mutation_returns_and_replays_its_stable_receipt() {
    let fixture = fixture("receipt-retry");
    let app = app(&fixture);
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let auth = aware_headers(&bearer, &identity, &generation);
    let (status, response_headers, status_body) =
        send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::OK, "{status_body}");
    assert_eq!(status_body["identity"], identity);
    assert_eq!(status_body["generation"], 0);
    assert_eq!(status_body["revision"], 0);
    assert_eq!(
        response_headers
            .get("Trackex-Recovery-Id")
            .unwrap()
            .to_str()
            .unwrap(),
        identity.as_str()
    );
    assert_eq!(
        response_headers
            .get("Trackex-Restore-Generation")
            .unwrap()
            .to_str()
            .unwrap(),
        "0"
    );
    assert_eq!(
        response_headers.get("Trackex-History-Revision").unwrap(),
        "0"
    );

    let operation_id = "input-operation-1";
    let mut ingest_headers = auth.clone();
    ingest_headers.insert(
        "Trackex-Operation-Id",
        HeaderValue::from_static(operation_id),
    );
    let payload = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1276,51.5072]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-old"}}]}"#;
    let (status, response_headers, ingest_body) =
        send(&app, "POST", "/v1/ingest/overland", ingest_headers, payload).await;
    assert_eq!(status, StatusCode::OK, "{ingest_body}");
    assert_eq!(ingest_body["receipt_id"], operation_id);
    assert_eq!(ingest_body["applied_revision"], 1);
    assert_eq!(ingest_body["received"], 1);
    assert_eq!(ingest_body["added"], 1);
    assert_eq!(
        response_headers.get("Trackex-History-Revision").unwrap(),
        "1"
    );

    let receipt_path = format!("/v1/history/inputs/{operation_id}");
    let (status, response_headers, receipt) =
        send(&app, "GET", &receipt_path, auth.clone(), "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(response_headers["cache-control"], "no-store");
    assert_eq!(
        receipt,
        json!({
            "recovery_id": identity, "operation_id": operation_id,
            "generation": 0, "revision": 1, "received": 1, "added": 1, "dropped_deleted": 0, "breaks": 0
        })
    );

    let operation_id = "delete-operation-1";
    let mut delete_headers = auth.clone();
    delete_headers.insert(
        "Trackex-Operation-Id",
        HeaderValue::from_static(operation_id),
    );
    let run = |revision: &'static str| {
        let app = app.clone();
        let mut delete_headers = delete_headers.clone();
        delete_headers.insert(
            "Trackex-History-Revision",
            HeaderValue::from_static(revision),
        );
        async move { send(&app, "DELETE", "/v1/days/2026-06-14", delete_headers, "").await }
    };
    // A revision ahead of the head was never authorised.
    let (status, _, held) = run("2").await;
    assert_eq!(status, StatusCode::CONFLICT, "{held}");
    assert_eq!(held["error"]["code"], "history_recovery_changed");
    let (status, response_headers, first) = run("1").await;
    assert_eq!(status, StatusCode::OK, "{first}");
    assert_eq!(first["receipt_id"], operation_id);
    assert_eq!(first["applied_revision"], 2);
    assert_eq!(first["deleted"], 1);
    assert_eq!(
        response_headers.get("Trackex-History-Revision").unwrap(),
        "2"
    );

    // The authorised revision is part of the request: another one under the same ID is a reuse.
    let (status, _, reused) = run("0").await;
    assert_eq!(status, StatusCode::CONFLICT, "{reused}");
    assert_eq!(reused["error"]["code"], "operation_id_reused");
    let (status, _, reused) = run("2").await;
    assert_eq!(status, StatusCode::CONFLICT, "{reused}");
    assert_eq!(reused["error"]["code"], "operation_id_reused");
    let (status, response_headers, retry) = run("1").await;
    assert_eq!(status, StatusCode::OK, "{retry}");
    assert_eq!(retry["receipt_id"], operation_id);
    assert_eq!(retry["applied_revision"], 2);
    assert_eq!(retry["deleted"], 1);
    assert_eq!(
        response_headers.get("Trackex-History-Revision").unwrap(),
        "2"
    );

    let receipt_path = format!("/v1/history/deletions/{operation_id}");
    let (status, _, receipt) = send(&app, "GET", &receipt_path, auth, "").await;
    assert_eq!(status, StatusCode::OK, "{receipt}");
    assert_eq!(receipt["recovery_id"], identity);
    assert_eq!(receipt["operation_id"], operation_id);
    assert_eq!(receipt["generation"], 0);
    assert_eq!(receipt["revision"], 2);
    assert_eq!(receipt["removed"], 1);
    assert_eq!(receipt["suppressed"], 1);
    assert_eq!(receipt["kept"], 0);

    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

#[tokio::test]
async fn managed_credentials_can_rotate_and_revoke_after_verified_admission() {
    let fixture = fixture("rotate-revoke");
    let app = app(&fixture);
    let (bearer, identity, _) = pair(&app, &fixture.old_invitation).await;
    let auth = |bearer: &str| {
        headers(&[
            ("Authorization", &format!("Bearer {bearer}")),
            ("Trackex-Recovery", "1"),
        ])
    };
    let (status, _, receipt) = send(&app, "POST", "/v1/device/rotate", auth(&bearer), "").await;
    assert_eq!(status, StatusCode::OK);
    let successor = receipt["token"].as_str().unwrap();
    assert!(successor != bearer);
    let (status, _, receipt) = send(&app, "GET", "/v1/history/status", auth(successor), "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(receipt["identity"], identity);
    assert_eq!(receipt["revision"], 0);
    let (status, _, _) = send(&app, "POST", "/v1/device/revoke", auth(successor), "").await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    let (status, _, _) = send(&app, "GET", "/v1/history/status", auth(successor), "").await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

/// The managed gate lets a replaced bearer whose successor nobody presented through to the rotation,
/// and to nothing else, also after the grace window.
#[tokio::test]
async fn a_managed_hub_lets_a_replaced_bearer_fetch_its_lost_successor_only() {
    const DAY: i64 = 86_400_000;
    for (tag, presented) in [("lost-used", true), ("lost-expired", false)] {
        let fixture = fixture(tag);
        let now = Arc::new(AtomicI64::new(NOW));
        let reader = Arc::clone(&now);
        let app = app_at(&fixture, Arc::new(move || reader.load(Ordering::SeqCst)));
        let (old, identity, generation) = pair(&app, &fixture.old_invitation).await;
        let auth = |bearer: &str| aware_headers(bearer, &identity, &generation);
        let (status, _, body) = send(&app, "POST", "/v1/device/rotate", auth(&old), "").await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let successor = body["token"].as_str().unwrap().to_owned();

        now.store(NOW + 3 * DAY, Ordering::SeqCst);
        for (method, path) in [
            ("GET", "/v1/history/status"),
            ("GET", "/v1/days"),
            ("POST", "/v1/device/revoke"),
        ] {
            let (status, _, body) = send(&app, method, path, auth(&old), "").await;
            assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{path}: {body}");
            assert_eq!(body["error"]["code"], "rotation_pending", "{path}");
        }
        let mut delete = auth(&old);
        delete.insert(
            "Trackex-Operation-Id",
            HeaderValue::from_static("delete-operation-1"),
        );
        delete.insert("Trackex-History-Revision", HeaderValue::from_static("0"));
        let (status, _, body) = send(&app, "DELETE", "/v1/days/2026-06-14", delete, "").await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
        assert_eq!(body["error"]["code"], "rotation_pending");

        let (status, _, body) = send(&app, "POST", "/v1/device/rotate", auth(&old), "").await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert!(body["token"] == successor.as_str(), "the successor changed");

        // It ends with the first use of the successor, or with its own expiry.
        if presented {
            let (status, _, body) =
                send(&app, "GET", "/v1/history/status", auth(&successor), "").await;
            assert_eq!(status, StatusCode::OK, "{body}");
            assert_eq!(body["revision"], 0);
        } else {
            now.store(NOW + 30 * DAY, Ordering::SeqCst);
        }
        for (method, path) in [("GET", "/v1/history/status"), ("POST", "/v1/device/rotate")] {
            let (status, _, body) = send(&app, method, path, auth(&old), "").await;
            assert_eq!(status, StatusCode::UNAUTHORIZED, "{path}: {body}");
        }
        drop(app);
        std::fs::remove_dir_all(&fixture.dir).unwrap();
    }
}

/// HUB-03 (review 1209): credential changes never advance the history revision, so a database
/// volume rolled back past a revocation and an invitation redemption still proves against the
/// current authority. The independent credential record now holds the restored copy instead of
/// reviving the revoked bearer and the redeemed invitation.
#[tokio::test]
async fn a_volume_rollback_past_a_revocation_holds_authentication() {
    let fixture = fixture("credential-rollback");
    let auth = |bearer: &str| {
        headers(&[
            ("Authorization", &format!("Bearer {bearer}")),
            ("Trackex-Recovery", "1"),
        ])
    };
    let hub = app(&fixture);
    let (first, _, _) = pair(&hub, &fixture.old_invitation).await;
    let (status, _, _) = send(&hub, "GET", "/v1/history/status", auth(&first), "").await;
    assert_eq!(status, StatusCode::OK);
    drop(hub);

    // The provider snapshots the database volume.
    checkpoint(&fixture.database);
    let saved = fixture.dir.join("volume.sqlite");
    std::fs::copy(&fixture.database, &saved).unwrap();

    // Later: a second phone pairs and the first is revoked.
    let hub = app(&fixture);
    let (second, _, _) = pair(&hub, &fixture.fresh_invitation).await;
    let (status, _, _) = send(&hub, "POST", "/v1/device/revoke", auth(&first), "").await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    drop(hub);

    // The old volume comes back; the authority and the record store are intact.
    checkpoint(&fixture.database);
    drop_sidecars(&fixture.database);
    std::fs::copy(&saved, &fixture.database).unwrap();
    let hub = app(&fixture);
    let (status, _, body) = send(&hub, "GET", "/v1/history/status", auth(&first), "").await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    let (status, _, body) = send(
        &hub,
        "POST",
        "/v1/pair",
        headers(&[("Trackex-Recovery", "1")]),
        &json!({ "code": fixture.fresh_invitation, "device_name": "synthetic client" }).to_string(),
    )
    .await;
    assert_ne!(status, StatusCode::OK, "{body}");
    let (status, _, _) = send(&hub, "GET", "/v1/history/status", auth(&second), "").await;
    assert_ne!(status, StatusCode::OK);
    drop(hub);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

#[tokio::test]
async fn managed_watch_gap_marks_only_its_install_and_follows_the_nearest_late_successor() {
    use hub::api::ingest::{WATCH_GAPS_PATH, parse_timestamp};

    let fixture = fixture("watch-gap");
    let app = app(&fixture);
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let marker_time = parse_timestamp("2026-06-14T11:00:20Z").unwrap().0;
    let watch = |install: &str, second: u32| {
        json!({
            "type": "Feature", "geometry": {"type": "Point", "coordinates": [-0.1, 51.5]},
            "properties": {"timestamp": format!("2026-06-14T11:00:{second:02}Z"), "device_id": install, "trackex_source": "watch"}
        })
    };
    let mutation = |id: &'static str| {
        let mut result = aware_headers(&bearer, &identity, &generation);
        result.insert("Trackex-Operation-Id", HeaderValue::from_static(id));
        result
    };
    let gap_payload = json!({
        "locations": [watch("watch-a", 10), watch("watch-a", 40), watch("watch-b", 30)],
        "watch_privacy_gaps": [{"device_id": "watch-a", "after_ms": marker_time}]
    })
    .to_string();
    let (status, _, _) = send(
        &app,
        "POST",
        "/v1/ingest/overland",
        mutation("wrong-route"),
        &gap_payload,
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (status, _, first) = send(
        &app,
        "POST",
        WATCH_GAPS_PATH,
        mutation("first-gap"),
        &gap_payload,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{first}");
    let (status, _, again) = send(
        &app,
        "POST",
        WATCH_GAPS_PATH,
        mutation("first-gap"),
        &gap_payload,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{again}");
    assert_eq!(again, first);
    let conn = Connection::open(&fixture.database).unwrap();
    // Every stored point: its install, seconds from the marker and effective break.
    let rows = || {
        hub::store::geometry::day_points_page(&conn, "2026-06-14", 0, 50)
            .unwrap()
            .into_iter()
            .map(|p| (p.device_id, (p.ts_ms - marker_time) / 1_000, p.break_before))
            .collect::<Vec<_>>()
    };
    let row = |install: &str, offset: i64, broken: bool| (install.to_owned(), offset, broken);
    assert_eq!(
        rows(),
        [
            row("watch-a", -10, false),
            row("watch-b", 10, false),
            row("watch-a", 20, true),
        ]
    );

    let later = json!({"locations":[watch("watch-a",30)]}).to_string();
    let (status, _, result) = send(
        &app,
        "POST",
        "/v1/ingest/overland",
        mutation("earlier-successor"),
        &later,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{result}");
    assert_eq!(
        rows(),
        [
            row("watch-a", -10, false),
            row("watch-a", 10, true),
            row("watch-b", 10, false),
            row("watch-a", 20, false),
        ]
    );
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM watch_privacy_gap", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    drop(conn);
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

fn app_with_gate(fixture: &Fixture) -> (axum::Router, RecoveryGate) {
    let gate = RecoveryGate::new(fixture.database.clone(), fixture.recovery.clone());
    let clock = Arc::new(|| NOW);
    let app = hub::api::managed_router(
        ApiState::with_clock(fixture.database.clone(), clock),
        gate.clone(),
    );
    (app, gate)
}

#[tokio::test]
async fn managed_readiness_is_independent_of_pending_pairing_body() {
    managed_readiness_during_body("pending-pair", "/v1/pair").await;
}

#[tokio::test]
async fn managed_readiness_is_independent_of_pending_mutation_body() {
    managed_readiness_during_body("pending-mutation", "/v1/ingest/overland").await;
}

async fn managed_readiness_during_body(tag: &str, path: &str) {
    let fixture = fixture(tag);
    let (app, gate) = app_with_gate(&fixture);
    let extra = if path == "/v1/pair" {
        String::new()
    } else {
        let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
        format!(
            "Authorization: Bearer {bearer}\r\nTrackex-Recovery-Id: {identity}\r\n\
             Trackex-Restore-Generation: {generation}\r\nTrackex-Operation-Id: synthetic-input\r\n"
        )
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut stream = TcpStream::connect(addr).await.unwrap();
    let headers = format!(
        "POST {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Trackex-Recovery: 1\r\n{extra}Expect: 100-continue\r\nContent-Length: 128\r\n\r\n"
    );
    stream.write_all(headers.as_bytes()).await.unwrap();
    let mut interim = [0; b"HTTP/1.1 100 Continue\r\n\r\n".len()];
    tokio::time::timeout(Duration::from_secs(3), stream.read_exact(&mut interim))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&interim, b"HTTP/1.1 100 Continue\r\n\r\n");
    assert!(
        tokio::time::timeout(Duration::from_secs(2), gate.ready())
            .await
            .expect("body read prevented managed readiness")
    );
    let mut response = String::new();
    tokio::time::timeout(
        Duration::from_secs(25),
        stream.read_to_string(&mut response),
    )
    .await
    .expect("body read had no deadline")
    .unwrap();
    assert!(response.starts_with("HTTP/1.1 408 "), "{response}");
    server.abort();
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

#[tokio::test]
async fn managed_warmer_waits_for_proof_and_warms_after_ingest() {
    let fixture = fixture("managed-warming");
    let witness_file = fixture.recovery.authority.join("authority.json");
    let app = app(&fixture);
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let auth = aware_headers(&bearer, &identity, &generation);
    ingest(
        &app,
        &auth,
        "first-warm-input",
        &overland("fixture", "2026-06-14T11:00:00Z", 0.0),
    )
    .await;
    drop(app);

    let held_file = witness_file.with_extension("held");
    std::fs::rename(&witness_file, &held_file).unwrap();
    let gate = RecoveryGate::new(fixture.database.clone(), fixture.recovery.clone());
    let state = ApiState::with_clock_and_warmer(fixture.database.clone(), Arc::new(|| NOW));
    let app = hub::api::managed_router(state, gate.clone());
    assert!(!gate.ready().await);
    let warm_rows = || -> i64 {
        Connection::open(&fixture.database)
            .unwrap()
            .query_row("SELECT count(*) FROM day_geometry", [], |row| row.get(0))
            .unwrap()
    };
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(warm_rows(), 0);
    std::fs::rename(&held_file, &witness_file).unwrap();
    let wait_for_geometry = || async {
        tokio::time::timeout(Duration::from_secs(10), async {
            while warm_rows() != 4 {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await
        .expect("admitted geometry was not warmed");
    };
    wait_for_geometry().await;

    ingest(
        &app,
        &auth,
        "second-warm-input",
        &overland("fixture", "2026-06-14T11:01:00Z", 0.001),
    )
    .await;
    wait_for_geometry().await;
    let mut request = Request::get("/v1/tiles/12/2048/1362?v=1")
        .body(Body::empty())
        .unwrap();
    *request.headers_mut() = auth;
    let tile = app.clone().oneshot(request).await.unwrap();
    assert_eq!(tile.status(), StatusCode::OK);
    assert!(tile.headers().contains_key("etag"));
    let body = axum::body::to_bytes(tile.into_body(), 1_048_576)
        .await
        .unwrap();
    assert!(!hub::geo::tiles::decode(&body).unwrap().is_empty());
    assert!(gate.ready().await);
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

#[tokio::test]
async fn unauthenticated_requests_do_no_proof_work_and_steady_state_reuses_the_proof() {
    let fixture = fixture("no-proof-before-auth");
    let (app, gate) = app_with_gate(&fixture);
    let opted_in = || headers(&[("Trackex-Recovery", "1")]);
    let unknown_bearer = format!("Bearer {}", token::new_secret());
    for (method, path, request_headers) in [
        ("GET", "/v1/days", opted_in()),
        ("GET", "/v1/history/status", opted_in()),
        ("POST", "/v1/ingest/overland", opted_in()),
        (
            "GET",
            "/v1/days",
            headers(&[
                ("Trackex-Recovery", "1"),
                ("Authorization", &unknown_bearer),
            ]),
        ),
    ] {
        let (status, _, body) = send(&app, method, path, request_headers, "{}").await;
        assert_eq!(status, StatusCode::UNAUTHORIZED, "{method} {path} {body}");
    }
    assert_eq!(gate.proof_counts(), (0, 0), "no proof before a bearer");

    // Pairing has no bearer, so it is the first proof and the one full scan of this process.
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    assert_eq!(gate.proof_counts().1, 1);
    let auth = aware_headers(&bearer, &identity, &generation);
    for _ in 0..3 {
        let (status, _, body) = send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    let mut ingest_headers = auth.clone();
    ingest_headers.insert(
        "Trackex-Operation-Id",
        HeaderValue::from_static("steady-input-1"),
    );
    let payload = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1276,51.5072]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-old"}}]}"#;
    let (status, _, body) =
        send(&app, "POST", "/v1/ingest/overland", ingest_headers, payload).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["applied_revision"], 1);
    let (status, _, body) = send(&app, "GET", "/v1/history/status", auth, "").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["revision"], 1);
    assert_eq!(
        gate.proof_counts().1,
        1,
        "reads and an ingest reuse the proved state"
    );

    let before = gate.proof_counts();
    let (status, _, _) = send(&app, "GET", "/v1/days", opted_in(), "").await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(gate.proof_counts(), before);
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

#[tokio::test]
async fn an_out_of_band_revision_or_replaced_file_is_proved_again_and_a_fork_stays_held() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = fixture("reprove");
    let (app, gate) = app_with_gate(&fixture);
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let auth = aware_headers(&bearer, &identity, &generation);
    let (status, _, _) = send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(gate.proof_counts().1, 1);

    // An uncached writer appends a revision; the gate verifies only the new journal records and
    // rescans the history because the marker moved.
    {
        let mut conn = Connection::open(&fixture.database).unwrap();
        let mut witness = Witness::lock(
            &fixture.recovery.authority,
            &fixture.recovery.journal,
            &conn,
        )
        .unwrap();
        witness
            .delete_day(&mut conn, "out-of-band", "2026-06-14")
            .unwrap();
    }
    let (status, _, body) = send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["revision"], 1);
    assert_eq!(gate.proof_counts().1, 2);

    // A replaced file with the same marker but different history is a fork: held, and the
    // failed scan is not repeated for the same inputs.
    checkpoint(&fixture.database);
    let forked = fixture.dir.join("forked.sqlite");
    std::fs::copy(&fixture.database, &forked).unwrap();
    Connection::open(&forked)
        .unwrap()
        .execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('phone-old', 1, 'phone')",
            [],
        )
        .unwrap();
    drop_sidecars(&forked);
    std::fs::set_permissions(&forked, std::fs::Permissions::from_mode(0o600)).unwrap();
    drop_sidecars(&fixture.database);
    std::fs::rename(&forked, &fixture.database).unwrap();
    for _ in 0..2 {
        let (status, _, body) = send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
        assert_eq!(body["error"]["code"], "history_unavailable");
    }
    assert_eq!(gate.proof_counts().1, 3);
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

/// M1 (R2): a pairing request with an unknown, malformed or used code is refused by a read-only
/// invitation check before any proof work, so a cold gate cannot be driven into a full scan.
#[tokio::test]
async fn pairing_checks_the_invitation_before_any_proof_work() {
    let fixture = fixture("pair-before-proof");
    let (app, gate) = app_with_gate(&fixture);
    let opted_in = || headers(&[("Trackex-Recovery", "1")]);
    let unknown = json!({ "code": token::new_secret(), "device_name": "probe" }).to_string();
    let (status, _, body) = send(&app, "POST", "/v1/pair", opted_in(), &unknown).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED, "{body}");
    assert_eq!(body["error"]["code"], "invitation_invalid");
    let (status, _, _) = send(&app, "POST", "/v1/pair", opted_in(), "{\"code\":1}").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(gate.proof_counts(), (0, 0), "no proof before an invitation");

    let _ = pair(&app, &fixture.old_invitation).await;
    assert_eq!(gate.proof_counts(), (1, 1));
    let used = json!({ "code": fixture.old_invitation, "device_name": "again" }).to_string();
    let (status, _, _) = send(&app, "POST", "/v1/pair", opted_in(), &used).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(gate.proof_counts(), (1, 1));
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

/// R2: a cached proof is never reused after history rows change in place on the same file with
/// the same marker; the trigger-kept change counter forces a full proof, which holds. Dropping
/// a counter trigger first does not help: the cache is then never used.
#[tokio::test]
async fn an_in_place_history_edit_forces_a_full_proof_and_holds() {
    for drop_trigger in [false, true] {
        let fixture = fixture(if drop_trigger {
            "in-place-trigger"
        } else {
            "in-place"
        });
        let (app, gate) = app_with_gate(&fixture);
        let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
        let auth = aware_headers(&bearer, &identity, &generation);
        let mut ingest_headers = auth.clone();
        ingest_headers.insert(
            "Trackex-Operation-Id",
            HeaderValue::from_static("in-place-input-1"),
        );
        let payload = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1276,51.5072]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-old"}}]}"#;
        let (status, _, body) =
            send(&app, "POST", "/v1/ingest/overland", ingest_headers, payload).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let (status, _, _) = send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
        assert_eq!(status, StatusCode::OK);
        let scans = gate.proof_counts().1;

        {
            let conn = Connection::open(&fixture.database).unwrap();
            if drop_trigger {
                conn.execute_batch("DROP TRIGGER history_changes_points_update")
                    .unwrap();
            }
            let changed = conn
                .execute("UPDATE points SET lat = lat + 0.001", [])
                .unwrap();
            assert_eq!(changed, 1);
        }
        for _ in 0..2 {
            let (status, _, body) = send(&app, "GET", "/v1/history/status", auth.clone(), "").await;
            assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
            assert_eq!(body["error"]["code"], "history_unavailable");
        }
        assert!(
            gate.proof_counts().1 > scans,
            "the edit forced a full proof"
        );
        drop(app);
        std::fs::remove_dir_all(&fixture.dir).unwrap();
    }
}

/// One synthetic Overland fix as an ingest body.
fn overland(device: &str, time: &str, lon: f64) -> String {
    json!({"locations": [{
        "type": "Feature",
        "geometry": {"type": "Point", "coordinates": [lon, 51.5]},
        "properties": {"timestamp": time, "device_id": device}
    }]})
    .to_string()
}

async fn ingest(app: &axum::Router, auth: &HeaderMap, operation_id: &str, body: &str) -> u64 {
    let mut request_headers = auth.clone();
    request_headers.insert(
        "Trackex-Operation-Id",
        HeaderValue::from_str(operation_id).unwrap(),
    );
    let (status, _, reply) = send(app, "POST", "/v1/ingest/overland", request_headers, body).await;
    assert_eq!(status, StatusCode::OK, "{reply}");
    reply["applied_revision"].as_u64().unwrap()
}

fn stored(database: &Path) -> Vec<String> {
    let conn = Connection::open(database).unwrap();
    let mut stmt = conn
        .prepare("SELECT device_id FROM points ORDER BY ts_ms, device_id")
        .unwrap();
    stmt.query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

/// H3: the owner deletes a day at revision R while another device's fix and the phone's own
/// queued batch land before the delete. The hub applies the day predicate at its head but keeps
/// the other device's later fix, removes the fixes accepted by R and the listed own batch, binds
/// R and the listed IDs into the request, and refuses a revision ahead of its head or another
/// generation.
#[tokio::test]
async fn an_authorised_day_delete_keeps_later_input_of_other_writers() {
    let fixture = fixture("authorised-day");
    let app = app(&fixture);
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let auth = aware_headers(&bearer, &identity, &generation);
    let r = ingest(
        &app,
        &auth,
        "phone-batch-1",
        &overland("phone-a", "2026-06-14T09:00:00Z", -0.10),
    )
    .await;
    assert_eq!(r, 1, "the owner sees revision 1 when deleting the day");
    // After the tap: another device's fix, then the phone's own batch queued ahead of the delete.
    assert_eq!(
        ingest(
            &app,
            &auth,
            "other-batch-1",
            &overland("phone-b", "2026-06-14T10:00:00Z", -0.11),
        )
        .await,
        2
    );
    assert_eq!(
        ingest(
            &app,
            &auth,
            "phone-batch-2",
            &overland("phone-a", "2026-06-14T11:00:00Z", -0.12),
        )
        .await,
        3
    );
    // Another device's fix on another day is outside the predicate whatever its revision.
    assert_eq!(
        ingest(
            &app,
            &auth,
            "other-batch-2",
            &overland("phone-b", "2026-06-15T10:00:00Z", -0.13),
        )
        .await,
        4
    );

    let delete = |operation_id: &'static str, revision: &'static str, generation: &str| {
        let mut request_headers = aware_headers(&bearer, &identity, generation);
        request_headers.insert(
            "Trackex-Operation-Id",
            HeaderValue::from_static(operation_id),
        );
        request_headers.insert(
            "Trackex-History-Revision",
            HeaderValue::from_static(revision),
        );
        request_headers
    };
    let own = json!({"own_operations": ["phone-batch-2"]}).to_string();

    // Ahead of the head, or in another generation: refused, nothing removed.
    let (status, _, held) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete("day-delete-1", "5", &generation),
        &own,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{held}");
    assert_eq!(held["error"]["code"], "history_recovery_changed");
    let (status, _, held) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete("day-delete-1", "1", "1"),
        &own,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{held}");
    assert_eq!(held["error"]["code"], "history_recovery_changed");
    assert_eq!(stored(&fixture.database).len(), 4);

    let (status, response_headers, first) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete("day-delete-1", "1", &generation),
        &own,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{first}");
    assert_eq!(first["receipt_id"], "day-delete-1");
    assert_eq!(first["applied_revision"], 5);
    assert_eq!(first["deleted"], 2);
    assert_eq!(first["suppressed"], 2);
    assert_eq!(response_headers["Trackex-History-Revision"], "5");
    assert_eq!(stored(&fixture.database), ["phone-b", "phone-b"]);

    // The same ID, revision and list return the original receipt, after more input too.
    ingest(
        &app,
        &auth,
        "other-batch-3",
        &overland("phone-b", "2026-06-14T12:00:00Z", -0.14),
    )
    .await;
    let (status, response_headers, retry) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete("day-delete-1", "1", &generation),
        &json!({"own_operations": ["phone-batch-2"]}).to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{retry}");
    assert_eq!(retry, first);
    assert_eq!(response_headers["Trackex-History-Revision"], "6");
    assert_eq!(stored(&fixture.database).len(), 3);

    // The same ID with another revision or another list is a reuse.
    for (revision, body) in [
        ("2", own.as_str()),
        ("1", ""),
        ("1", r#"{"own_operations":[]}"#),
    ] {
        let mut request_headers = delete("day-delete-1", "1", &generation);
        request_headers.insert(
            "Trackex-History-Revision",
            HeaderValue::from_str(revision).unwrap(),
        );
        let (status, _, reused) =
            send(&app, "DELETE", "/v1/days/2026-06-14", request_headers, body).await;
        assert_eq!(status, StatusCode::CONFLICT, "{revision} {body}: {reused}");
        assert_eq!(reused["error"]["code"], "operation_id_reused");
    }
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

/// The area route takes the same authorisation in its body: later input inside the circle from
/// another writer survives, the listed own batch goes, and malformed lists are refused.
#[tokio::test]
async fn an_authorised_area_delete_keeps_later_input_and_checks_its_list() {
    let fixture = fixture("authorised-area");
    let app = app(&fixture);
    let (bearer, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let auth = aware_headers(&bearer, &identity, &generation);
    let r = ingest(
        &app,
        &auth,
        "phone-batch-1",
        &overland("phone-a", "2026-06-14T09:00:00Z", -0.1),
    )
    .await;
    ingest(
        &app,
        &auth,
        "other-batch-1",
        &overland("phone-b", "2026-06-14T09:30:00Z", -0.1),
    )
    .await;
    ingest(
        &app,
        &auth,
        "phone-batch-2",
        &overland("phone-a", "2026-06-14T10:00:00Z", -0.1),
    )
    .await;
    let mut request_headers = auth.clone();
    request_headers.insert("Trackex-Operation-Id", HeaderValue::from_static("area-1"));
    request_headers.insert(
        "Trackex-History-Revision",
        HeaderValue::from_str(&r.to_string()).unwrap(),
    );
    let area = |own: Value| {
        json!({"lat": 51.5, "lon": -0.1, "radius_m": 100, "own_operations": own}).to_string()
    };
    let too_many: Vec<String> = (0..65).map(|k| format!("batch-{k}")).collect();
    for body in [
        area(json!(too_many)),
        area(json!(["phone-batch-2", "phone-batch-2"])),
        area(json!(["not a token"])),
        json!({"lat": 51.5, "lon": -0.1, "radius_m": 100, "name": "home"}).to_string(),
    ] {
        let (status, _, refused) = send(
            &app,
            "POST",
            "/v1/points/delete-area",
            request_headers.clone(),
            &body,
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{body}: {refused}");
        assert_eq!(refused["error"]["code"], "invalid_body");
    }
    assert_eq!(stored(&fixture.database).len(), 3);
    let (status, _, deleted) = send(
        &app,
        "POST",
        "/v1/points/delete-area",
        request_headers,
        &area(json!(["phone-batch-2"])),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{deleted}");
    assert_eq!(deleted["deleted"], 2);
    assert_eq!(stored(&fixture.database), ["phone-b"]);
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

/// H3: `own_operations` names only the deleting device's own batches. Phone A cannot list phone
/// B's batch accepted after R to delete it: the whole request is 409 and nothing is removed.
/// Without the listing B's later fix survives, and B itself may list its own batch.
#[tokio::test]
async fn an_authorised_delete_refuses_another_devices_operation() {
    let fixture = fixture("authorised-foreign");
    let app = app(&fixture);
    let (bearer_a, identity, generation) = pair(&app, &fixture.old_invitation).await;
    let (bearer_b, _, _) = pair(&app, &fixture.fresh_invitation).await;
    let auth_a = aware_headers(&bearer_a, &identity, &generation);
    let auth_b = aware_headers(&bearer_b, &identity, &generation);
    let r = ingest(
        &app,
        &auth_a,
        "a-batch-1",
        &overland("phone-a", "2026-06-14T09:00:00Z", -0.10),
    )
    .await;
    ingest(
        &app,
        &auth_b,
        "b-batch-1",
        &overland("phone-b", "2026-06-14T10:00:00Z", -0.11),
    )
    .await;
    let delete = |auth: &HeaderMap, operation_id: &'static str| {
        let mut request_headers = auth.clone();
        request_headers.insert(
            "Trackex-Operation-Id",
            HeaderValue::from_static(operation_id),
        );
        request_headers.insert(
            "Trackex-History-Revision",
            HeaderValue::from_str(&r.to_string()).unwrap(),
        );
        request_headers
    };
    let foreign = json!({"own_operations": ["b-batch-1"]}).to_string();

    let (status, _, held) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete(&auth_a, "a-day-1"),
        &foreign,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{held}");
    assert_eq!(held["error"]["code"], "history_recovery_changed");
    let area =
        json!({"lat": 51.5, "lon": -0.11, "radius_m": 5000, "own_operations": ["b-batch-1"]})
            .to_string();
    let (status, _, held) = send(
        &app,
        "POST",
        "/v1/points/delete-area",
        delete(&auth_a, "a-area-1"),
        &area,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{held}");
    assert_eq!(held["error"]["code"], "history_recovery_changed");
    assert_eq!(stored(&fixture.database), ["phone-a", "phone-b"]);

    // Without the listing A's delete keeps B's later fix.
    let (status, _, deleted) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete(&auth_a, "a-day-2"),
        "",
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{deleted}");
    assert_eq!(deleted["deleted"], 1);
    assert_eq!(stored(&fixture.database), ["phone-b"]);

    // B may list its own batch.
    let (status, _, deleted) = send(
        &app,
        "DELETE",
        "/v1/days/2026-06-14",
        delete(&auth_b, "b-day-1"),
        &foreign,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{deleted}");
    assert_eq!(deleted["deleted"], 1);
    assert!(stored(&fixture.database).is_empty());
    drop(app);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}

/// Issue 272 (from 255): a database, journal and authority all restored to the same earlier
/// checkpoint agree with each other, but the surviving replay record store proves later committed
/// history. Serving holds, through a warm proof cache and a cold one, and serves again once the
/// current files are put back.
#[tokio::test]
async fn serving_holds_a_checkpoint_older_than_the_retained_replay_store() {
    let fixture = fixture("older-checkpoint");
    let (hub, gate) = app_with_gate(&fixture);
    let (bearer, identity, generation) = pair(&hub, &fixture.old_invitation).await;
    let auth = aware_headers(&bearer, &identity, &generation);
    assert_eq!(
        ingest(
            &hub,
            &auth,
            "older-input-1",
            &overland("phone-a", "2026-06-14T11:00:00Z", -0.12)
        )
        .await,
        1
    );
    let journal_file = fixture.recovery.journal.join("journal.json");
    let authority_file = fixture.recovery.authority.join("authority.json");
    let files = [
        (fixture.database.clone(), "database"),
        (journal_file, "journal"),
        (authority_file, "authority"),
    ];
    let save = |tag: &str| {
        checkpoint(&fixture.database);
        for (path, name) in &files {
            std::fs::copy(path, fixture.dir.join(format!("{tag}-{name}"))).unwrap();
        }
    };
    let put_back = |tag: &str| {
        drop_sidecars(&fixture.database);
        for (path, name) in &files {
            std::fs::copy(fixture.dir.join(format!("{tag}-{name}")), path).unwrap();
        }
    };
    save("checkpoint");
    // The proof at the checkpoint is admitted and cached.
    let (status, _, body) = send(&hub, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::OK, "{body}");

    assert_eq!(
        ingest(
            &hub,
            &auth,
            "older-input-2",
            &overland("phone-a", "2026-06-14T12:00:00Z", -0.11)
        )
        .await,
        2
    );
    save("current");

    // Everything but the replay record store goes back to the checkpoint.
    put_back("checkpoint");
    for _ in 0..2 {
        let (status, _, body) = send(&hub, "GET", "/v1/history/status", auth.clone(), "").await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    }
    let cold = app(&fixture);
    let (status, _, body) = send(&cold, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    drop(cold);

    // Control: with the replay store out of the way the same checkpoint is internally
    // consistent and serves, so the hold above came from the retained store.
    let records = fixture.recovery.deltas.join("records");
    let parked = fixture.dir.join("records-parked");
    std::fs::rename(&records, &parked).unwrap();
    let (status, _, body) = send(&hub, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    std::fs::rename(&parked, &records).unwrap();
    let (status, _, _) = send(&hub, "GET", "/v1/history/status", auth.clone(), "").await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);

    // The current files back in place: served again, so the hold was the rollback and not a
    // stuck cache.
    put_back("current");
    let (status, _, body) = send(&hub, "GET", "/v1/history/status", auth, "").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["revision"], 2);
    let _ = gate;
    drop(hub);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}
