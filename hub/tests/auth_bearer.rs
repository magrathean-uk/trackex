//! Interface 6 over HTTP: pairing, the bearer gate on every `/v1/` route, rotation with its
//! grace window and retry, sliding and maximum lifetime, and revocation.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicI64, Ordering};
use std::time::Duration;

use axum::body::Body;
use axum::extract::{Request, State};
use axum::middleware::{self, Next};
use axum::response::Response;
use hub::api::ApiState;
use hub::auth::token;
use hub::store::{Store, invitations};
use rusqlite::Connection;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc::{UnboundedSender, unbounded_channel};

const DAY: i64 = 86_400_000;
/// 2026-06-14T11:00:00Z.
const T0: i64 = 1_781_434_800_000;

struct Hub {
    dir: PathBuf,
    addr: SocketAddr,
    clock: Arc<AtomicI64>,
    state: ApiState,
    server: tokio::task::JoinHandle<()>,
}

impl Hub {
    async fn start(tag: &str) -> Self {
        Self::start_with(tag, None).await
    }

    /// [`Hub::start`], reporting on `parked` each time a request waits ([`report_parked`]).
    async fn start_with(tag: &str, parked: Option<UnboundedSender<()>>) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-auth-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("hub.sqlite");
        drop(Store::open(&db).unwrap());
        let clock = Arc::new(AtomicI64::new(T0));
        let reader = Arc::clone(&clock);
        let state =
            ApiState::with_clock(db.clone(), Arc::new(move || reader.load(Ordering::SeqCst)));
        let mut app = hub::cli::app_with(state.clone(), db);
        if let Some(parked) = parked {
            app = app.layer(middleware::from_fn_with_state(parked, report_parked));
        }
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        Self {
            dir,
            addr,
            clock,
            state,
            server,
        }
    }

    fn db(&self) -> Connection {
        Connection::open(self.dir.join("hub.sqlite")).unwrap()
    }

    fn set_time(&self, ms: i64) {
        self.clock.store(ms, Ordering::SeqCst);
    }

    /// A fresh invitation code, valid for an hour from the current clock.
    fn invite(&self) -> String {
        let code = token::new_secret();
        let now = self.clock.load(Ordering::SeqCst);
        invitations::insert_invitation(
            &self.db(),
            &token::sha256(code.as_bytes()),
            now,
            now + 3_600_000,
        )
        .unwrap();
        code
    }

    async fn send(&self, method: &str, path: &str, bearer: Option<&str>, body: &str) -> Reply {
        self.send_raw(method, path, bearer.map(|t| format!("Bearer {t}")), body)
            .await
    }

    async fn send_raw(
        &self,
        method: &str,
        path: &str,
        authorization: Option<String>,
        body: &str,
    ) -> Reply {
        let mut stream = TcpStream::connect(self.addr).await.unwrap();
        let mut req =
            format!("{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n");
        if let Some(value) = authorization {
            req.push_str(&format!("Authorization: {value}\r\n"));
        }
        if !body.is_empty() {
            req.push_str("Content-Type: application/json\r\n");
        }
        req.push_str(&format!("Content-Length: {}\r\n\r\n{body}", body.len()));
        stream.write_all(req.as_bytes()).await.unwrap();
        let mut raw = String::new();
        stream.read_to_string(&mut raw).await.unwrap();
        let status = raw[9..12].parse().unwrap();
        let body = raw
            .split_once("\r\n\r\n")
            .map(|(_, b)| b.to_owned())
            .unwrap_or_default();
        Reply { status, body, raw }
    }

    /// Pairs a device and returns `(device_id, token)`.
    async fn pair(&self) -> (String, String) {
        let code = self.invite();
        let reply = self.send("POST", "/v1/pair", None, &pair_body(&code)).await;
        assert_eq!(reply.status, 200, "{}", reply.raw);
        (reply.field("device_id"), reply.field("token"))
    }

    async fn rotate(&self, bearer: &str) -> Reply {
        self.send("POST", "/v1/device/rotate", Some(bearer), "")
            .await
    }

    /// Status of an authenticated probe: 404 means the bearer passed the gate, 401 that it did not.
    async fn probe(&self, bearer: &str) -> u16 {
        self.send("GET", "/v1/probe", Some(bearer), "").await.status
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.server.abort();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

struct Reply {
    status: u16,
    body: String,
    raw: String,
}

impl Reply {
    /// A top-level string member of a flat JSON reply.
    fn field(&self, name: &str) -> String {
        let key = format!("\"{name}\":\"");
        let start = self
            .body
            .find(&key)
            .unwrap_or_else(|| panic!("{name} in {}", self.raw))
            + key.len();
        let end = self.body[start..].find('"').unwrap() + start;
        self.body[start..end].to_owned()
    }

    fn assert_error(&self, status: u16, code: &str) {
        assert_eq!(self.status, status, "{}", self.raw);
        assert!(
            self.body
                .starts_with(&format!("{{\"error\":{{\"code\":\"{code}\",\"message\":\"")),
            "{}",
            self.raw
        );
    }
}

fn pair_body(code: &str) -> String {
    format!(r#"{{"code":"{code}","device_name":"G iPhone"}}"#)
}

#[tokio::test]
async fn auth_pair_redeems_an_invitation_once_and_stores_only_a_hash() {
    let hub = Hub::start("pair").await;
    let code = hub.invite();
    let first = hub.send("POST", "/v1/pair", None, &pair_body(&code)).await;
    assert_eq!(first.status, 200, "{}", first.raw);
    let device_id = first.field("device_id");
    let bearer = first.field("token");
    assert_eq!(device_id.len(), 36);
    assert!(token::is_bearer_shaped(&bearer));
    assert_eq!(first.field("expires_at"), "2026-07-14T11:00:00Z");
    assert!(!first.body.contains("reason"));

    let (hash, name): (Vec<u8>, String) = hub
        .db()
        .query_row(
            "SELECT bearer_hash, name FROM devices WHERE device_id = ?1",
            [&device_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(hash, token::sha256(bearer.as_bytes()));
    assert_eq!(name, "G iPhone");
    let dump: String = hub
        .db()
        .query_row(
            "SELECT group_concat(quote(bearer_hash) || name || device_id) FROM devices",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert!(!dump.contains(&bearer), "plaintext bearer stored");
    let linked: String = hub
        .db()
        .query_row("SELECT device_id FROM invitations", [], |r| r.get(0))
        .unwrap();
    assert_eq!(linked, device_id);
    assert_eq!(hub.probe(&bearer).await, 404);

    let reused = hub.send("POST", "/v1/pair", None, &pair_body(&code)).await;
    reused.assert_error(401, "invitation_invalid");
    let devices: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM devices", [], |r| r.get(0))
        .unwrap();
    assert_eq!(devices, 1, "a reused invitation created a device");
}

#[tokio::test]
async fn auth_pair_refuses_unknown_expired_and_malformed_requests() {
    let hub = Hub::start("pair-refusals").await;
    let unknown = hub
        .send("POST", "/v1/pair", None, &pair_body(&token::new_secret()))
        .await;
    unknown.assert_error(401, "invitation_invalid");

    let code = hub.invite();
    hub.set_time(T0 + 3_600_000);
    let expired = hub.send("POST", "/v1/pair", None, &pair_body(&code)).await;
    expired.assert_error(401, "invitation_invalid");

    hub.set_time(T0);
    let code = hub.invite();
    for body in [
        "".to_owned(),
        "not json".to_owned(),
        format!(r#"{{"code":"{code}"}}"#),
        format!(r#"{{"code":"{code}","device_name":""}}"#),
        format!(r#"{{"code":"{code}","device_name":"x","extra":1}}"#),
        format!(r#"{{"code":"{code}","code":"{code}","device_name":"x"}}"#),
        format!(r#"["{code}","G iPhone"]"#),
        r#"{"code":"short","device_name":"x"}"#.to_owned(),
    ] {
        hub.send("POST", "/v1/pair", None, &body)
            .await
            .assert_error(400, "invalid_body");
    }
    let big = format!(
        r#"{{"code":"{code}","device_name":"{}"}}"#,
        "x".repeat(5000)
    );
    hub.send("POST", "/v1/pair", None, &big)
        .await
        .assert_error(413, "payload_too_large");
    // None of the refusals consumed the invitation.
    let ok = hub.send("POST", "/v1/pair", None, &pair_body(&code)).await;
    assert_eq!(ok.status, 200, "{}", ok.raw);
}

/// Every malformed header shape, over HTTP. `route_gate.rs` goes through the whole route table.
#[tokio::test]
async fn auth_refuses_missing_wrong_malformed_and_revoked_bearers() {
    let hub = Hub::start("gate").await;
    let (device_id, bearer) = hub.pair().await;
    let routes = [
        ("POST", "/v1/device/rotate"),
        ("POST", "/v1/device/revoke"),
        ("GET", "/v1/days?from=2026-06-01&to=2026-06-30"),
        ("POST", "/v1/ingest/overland"),
        ("DELETE", "/v1/days/2026-06-14"),
        ("GET", "/v1"),
        ("GET", "/v1/probe"),
    ];
    let wrong = token::new_secret();
    let headers = [
        None,
        Some(format!("Bearer {wrong}")),
        Some(format!("Basic {bearer}")),
        Some(format!("Bearer {bearer}x+")),
        Some("Bearer".to_owned()),
    ];
    for (method, path) in routes {
        for header in &headers {
            hub.send_raw(method, path, header.clone(), "{bad")
                .await
                .assert_error(401, "unauthorized");
        }
    }
    // The bearer itself passes the gate: an unknown route is then 404, a known one works.
    assert_eq!(hub.probe(&bearer).await, 404);
    hub.send("GET", "/v1/probe", Some(&bearer), "")
        .await
        .assert_error(404, "not_found");
    assert_eq!(
        hub.send_raw("GET", "/v1/probe", Some(format!("bearer {bearer}")), "")
            .await
            .status,
        404
    );

    // Revoked from the box (`trackex-hub revoke` runs the same UPDATE).
    hub.db()
        .execute(
            "UPDATE devices SET revoked_ms = ?2 WHERE device_id = ?1",
            rusqlite::params![device_id, T0],
        )
        .unwrap();
    for (method, path) in routes {
        hub.send(method, path, Some(&bearer), "")
            .await
            .assert_error(401, "unauthorized");
    }
    // Public routes stay open.
    assert_eq!(hub.send("GET", "/healthz", None, "").await.status, 200);
    assert_eq!(hub.send("GET", "/readyz", None, "").await.status, 200);
}

#[tokio::test]
async fn auth_revoke_takes_no_body_and_then_refuses_the_bearer() {
    let hub = Hub::start("revoke").await;
    let (_, bearer) = hub.pair().await;
    hub.send("POST", "/v1/device/revoke", Some(&bearer), "{}")
        .await
        .assert_error(400, "invalid_body");
    let big = "x".repeat(10_000);
    hub.send("POST", "/v1/device/revoke", Some(&bearer), &big)
        .await
        .assert_error(400, "invalid_body");
    assert_eq!(hub.probe(&bearer).await, 404, "a refused revoke revoked");

    let done = hub
        .send("POST", "/v1/device/revoke", Some(&bearer), "")
        .await;
    assert_eq!(done.status, 204, "{}", done.raw);
    assert!(done.body.is_empty());
    hub.send("POST", "/v1/device/revoke", Some(&bearer), "")
        .await
        .assert_error(401, "unauthorized");
    assert_eq!(hub.probe(&bearer).await, 401);
}

#[tokio::test]
async fn auth_rotation_keeps_a_grace_window_and_retries_return_the_same_successor() {
    let hub = Hub::start("rotate").await;
    let (device_id, b0) = hub.pair().await;

    hub.set_time(T0 + DAY);
    hub.send("POST", "/v1/device/rotate", Some(&b0), "{}")
        .await
        .assert_error(400, "invalid_body");
    assert_eq!(
        hub.probe(&b0).await,
        404,
        "a refused rotate changed the bearer"
    );
    let first = hub.rotate(&b0).await;
    assert_eq!(first.status, 200, "{}", first.raw);
    assert_eq!(first.field("device_id"), device_id);
    let b1 = first.field("token");
    assert_ne!(b1, b0);
    assert!(token::is_bearer_shaped(&b1));
    assert_eq!(first.field("expires_at"), "2026-07-15T11:00:00Z");

    // The replaced bearer still works, and a retry with it returns the same successor.
    hub.set_time(T0 + DAY + 3_600_000);
    assert_eq!(hub.probe(&b0).await, 404);
    assert_eq!(hub.probe(&b1).await, 404);
    let retry = hub.rotate(&b0).await;
    assert_eq!(retry.status, 200, "{}", retry.raw);
    assert_eq!(retry.field("token"), b1);

    // The grace window ends 24 hours after the rotation (exclusive).
    hub.set_time(T0 + 2 * DAY - 1);
    assert_eq!(hub.probe(&b0).await, 404);
    hub.set_time(T0 + 2 * DAY);
    assert_eq!(hub.probe(&b0).await, 401);
    hub.rotate(&b0).await.assert_error(401, "unauthorized");
    assert_eq!(hub.probe(&b1).await, 404);

    // A further rotation ends the earlier bearer's grace at once.
    let b2 = hub.rotate(&b1).await.field("token");
    let b3 = hub.rotate(&b2).await.field("token");
    assert_eq!(hub.probe(&b1).await, 401);
    assert_eq!(hub.probe(&b2).await, 404);
    assert_eq!(hub.probe(&b3).await, 404);

    // The hub secret behind the successors is stored once; bearers are not.
    let secrets: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM hub_secret", [], |r| r.get(0))
        .unwrap();
    assert_eq!(secrets, 1);
}

/// The reply to a rotation is lost and the phone comes back after the grace window: the replaced
/// bearer fetches the same successor again and does nothing else, until the successor is used.
#[tokio::test]
async fn auth_a_lost_rotation_reply_does_not_end_the_pairing() {
    let hub = Hub::start("rotate-lost").await;
    let (_, old) = hub.pair().await;
    let successor = hub.rotate(&old).await.field("token");
    hub.set_time(T0 + 3 * DAY);
    let point = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[1,51]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"synthetic"}}]}"#;
    for (method, path, body) in [
        ("GET", "/v1/days", ""),
        ("GET", "/v1/device/rotate", ""),
        ("POST", "/v1/device/revoke", ""),
        ("POST", "/v1/ingest/overland", point),
        ("DELETE", "/v1/days/2026-06-14", ""),
        ("GET", "/v1/probe", ""),
    ] {
        hub.send(method, path, Some(&old), body)
            .await
            .assert_error(503, "rotation_pending");
    }
    let stored: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM points", [], |r| r.get(0))
        .unwrap();
    assert_eq!(stored, 0);

    // This reply can be lost as well.
    for _ in 0..2 {
        assert_eq!(hub.rotate(&old).await.field("token"), successor);
    }
    assert_eq!(hub.probe(&successor).await, 404);
    assert_eq!(hub.probe(&old).await, 401);
    hub.rotate(&old).await.assert_error(401, "unauthorized");
}

#[tokio::test]
async fn auth_a_replaced_bearer_stops_rotating_at_its_own_expiry() {
    let hub = Hub::start("rotate-lost-expiry").await;
    let (_, old) = hub.pair().await;
    let rotated = hub.rotate(&old).await;
    assert_eq!(rotated.status, 200, "{}", rotated.raw);
    hub.set_time(T0 + 30 * DAY - 1);
    hub.send("GET", "/v1/days", Some(&old), "")
        .await
        .assert_error(503, "rotation_pending");
    assert_eq!(
        hub.rotate(&old).await.field("token"),
        rotated.field("token")
    );
    hub.set_time(T0 + 30 * DAY);
    assert_eq!(hub.probe(&old).await, 401);
    hub.rotate(&old).await.assert_error(401, "unauthorized");
}

#[tokio::test]
async fn rotation_upgrades_a_legacy_grace_pair_without_repairing() {
    let hub = Hub::start("rotate-upgrade").await;
    let (id, original) = hub.pair().await;
    let secret = [42_u8; 32];
    let original_hash = token::sha256(original.as_bytes());
    let mut legacy_input = format!("trackex-hub rotate v1\0{id}\0").into_bytes();
    legacy_input.extend_from_slice(&original_hash);
    let legacy = token::base64url(&token::hmac_sha256(&secret, &legacy_input));
    let conn = hub.db();
    conn.execute(
        "INSERT INTO hub_secret (id, secret) VALUES (1, ?1)",
        [&secret[..]],
    )
    .unwrap();
    conn.execute(
        "UPDATE devices SET bearer_hash = ?1, previous_bearer_hash = ?2,
            previous_valid_until_ms = ?3 WHERE device_id = ?4",
        rusqlite::params![
            &token::sha256(legacy.as_bytes())[..],
            &original_hash[..],
            T0 + DAY,
            id
        ],
    )
    .unwrap();
    drop(conn);

    assert_eq!(hub.probe(&legacy).await, 404);
    let legacy_retry = hub.rotate(&original).await;
    assert_eq!(legacy_retry.status, 200);
    assert!(
        legacy_retry.field("token") == legacy,
        "the issued successor changed"
    );

    let rotated = hub.rotate(&legacy).await;
    assert_eq!(rotated.status, 200);
    let raw_input = format!("trackex-hub rotate v2\0{id}\0{legacy}");
    let expected = token::base64url(&token::hmac_sha256(&secret, raw_input.as_bytes()));
    assert!(
        rotated.field("token") == expected,
        "rotation did not use the raw bearer"
    );
    assert_eq!(hub.probe(&expected).await, 404);
    assert!(hub.rotate(&legacy).await.field("token") == expected);
    assert_eq!(hub.probe(&original).await, 401);
}

#[tokio::test]
async fn incomplete_delete_cannot_commit_after_revocation() {
    incomplete_delete_after_revocation(
        "revoke-area",
        "/v1/points/delete-area",
        r#"{"lat":51,"lon":1,"radius_m":10}"#,
    )
    .await;
}

#[tokio::test]
async fn incomplete_import_undo_cannot_commit_after_revocation() {
    incomplete_delete_after_revocation(
        "revoke-undo",
        "/v1/points/delete-keys",
        r#"{"source":"health","run":"synthetic-run","timestamps":["2026-06-14T11:00:00Z"]}"#,
    )
    .await;
}

/// F-193: an upload whose body is still arriving when its device is revoked stores nothing.
#[tokio::test]
async fn incomplete_upload_cannot_commit_after_revocation() {
    incomplete_delete_after_revocation(
        "revoke-upload",
        "/v1/ingest/overland",
        r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[1,51]},"properties":{"timestamp":"2026-06-14T11:00:10Z","device_id":"synthetic"}}]}"#,
    )
    .await;
}

/// Revokes the device between the headers and the body of a `path` request: 401, and the one point
/// stored before stays the only one.
async fn incomplete_delete_after_revocation(tag: &str, path: &str, body: &str) {
    let hub = Hub::start(tag).await;
    let (id, bearer) = hub.pair().await;
    let point = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[1,51]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"synthetic"}}]}"#;
    assert_eq!(
        hub.send("POST", "/v1/ingest/overland", Some(&bearer), point)
            .await
            .status,
        200
    );

    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let headers = format!(
        "POST {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Authorization: Bearer {bearer}\r\nExpect: 100-continue\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    stream.write_all(headers.as_bytes()).await.unwrap();
    let mut interim = [0; b"HTTP/1.1 100 Continue\r\n\r\n".len()];
    tokio::time::timeout(
        std::time::Duration::from_secs(3),
        stream.read_exact(&mut interim),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(&interim, b"HTTP/1.1 100 Continue\r\n\r\n");
    assert!(hub::store::auth::revoke_device(&hub.db(), &id, T0).unwrap());

    stream.write_all(body.as_bytes()).await.unwrap();
    let mut response = String::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(3),
        stream.read_to_string(&mut response),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(response.starts_with("HTTP/1.1 401 "), "{response}");
    let points: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM points", [], |row| row.get(0))
        .unwrap();
    assert_eq!(points, 1);
    let tombstones: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM deleted_keys", [], |row| row.get(0))
        .unwrap();
    assert_eq!(tombstones, 0);
}

#[tokio::test]
async fn auth_grace_never_outlives_the_pairing_deadline() {
    let hub = Hub::start("grace-cap").await;
    let (_, previous) = hub.pair().await;
    let maximum = T0 + 180 * DAY;

    // Put the current bearer just before its hard deadline. Authentication slides the current
    // expiry to the cap, while rotate still sees that the pre-use expiry can move and succeeds.
    hub.db()
        .execute(
            "UPDATE devices SET expires_ms = ?2 WHERE bearer_hash = ?1",
            rusqlite::params![token::sha256(previous.as_bytes()), maximum - 1],
        )
        .unwrap();
    hub.set_time(maximum - 2);
    let rotated = hub.rotate(&previous).await;
    assert_eq!(rotated.status, 200, "{}", rotated.raw);
    let current = rotated.field("token");
    let stored_grace: i64 = hub
        .db()
        .query_row(
            "SELECT previous_valid_until_ms FROM devices WHERE previous_bearer_hash = ?1",
            [token::sha256(previous.as_bytes()).as_slice()],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(stored_grace, maximum, "new grace exceeded the pairing cap");

    // Existing rows may already contain a later grace deadline. Classification still enforces
    // the pairing cap independently of that stored value.
    hub.db()
        .execute(
            "UPDATE devices SET previous_valid_until_ms = ?2 WHERE previous_bearer_hash = ?1",
            rusqlite::params![token::sha256(previous.as_bytes()), maximum + DAY],
        )
        .unwrap();
    hub.set_time(maximum - 1);
    assert_eq!(hub.probe(&previous).await, 404);
    assert_eq!(hub.probe(&current).await, 404);
    hub.set_time(maximum);
    assert_eq!(hub.probe(&previous).await, 401);
    assert_eq!(hub.probe(&current).await, 401);
}

#[tokio::test]
async fn auth_expiry_slides_with_use_and_stops_at_the_maximum_lifetime() {
    let hub = Hub::start("lifetime").await;
    let (_, idle) = hub.pair().await;
    let (_, active) = hub.pair().await;

    // Unused for 30 days: expired.
    hub.set_time(T0 + 30 * DAY - 1);
    assert_eq!(hub.probe(&active).await, 404);
    hub.set_time(T0 + 30 * DAY);
    assert_eq!(
        hub.probe(&idle).await,
        401,
        "an idle bearer outlived 30 days"
    );

    // Used every 20 days: still valid near the 180-day maximum, never past it.
    let mut t = T0 + 30 * DAY - 1;
    while t + 20 * DAY < T0 + 180 * DAY {
        t += 20 * DAY;
        hub.set_time(t);
        assert_eq!(hub.probe(&active).await, 404, "at day {}", (t - T0) / DAY);
    }
    // Within 30 days of the maximum, rotation cannot move the expiry: max_lifetime.
    hub.set_time(T0 + 175 * DAY);
    let capped = hub.rotate(&active).await;
    assert_eq!(capped.status, 200, "{}", capped.raw);
    assert_eq!(capped.field("token"), active);
    assert_eq!(capped.field("reason"), "max_lifetime");
    assert_eq!(capped.field("expires_at"), "2026-12-11T11:00:00Z");
    hub.set_time(T0 + 180 * DAY - 1);
    assert_eq!(hub.probe(&active).await, 404);
    hub.set_time(T0 + 180 * DAY);
    assert_eq!(hub.probe(&active).await, 401);
}

#[tokio::test]
async fn auth_rotation_issues_while_the_expiry_can_still_move() {
    let hub = Hub::start("rotate-near-max").await;
    let (_, bearer) = hub.pair().await;
    // Unused since pairing: the stored expiry is day 30; a rotation on day 29 moves it to day 59.
    hub.set_time(T0 + 29 * DAY);
    let rotated = hub.rotate(&bearer).await;
    assert_eq!(rotated.status, 200, "{}", rotated.raw);
    assert_ne!(rotated.field("token"), bearer);
    assert!(!rotated.body.contains("reason"));
    assert_eq!(rotated.field("expires_at"), "2026-08-12T11:00:00Z");
}

/// Sends on `parked` whenever the rest of the request has been polled and is waiting. The body
/// is received first, so a bearer probe or a pairing then has nothing left to wait for but its
/// store work: that work has been submitted when the first message arrives.
async fn report_parked(
    State(parked): State<UnboundedSender<()>>,
    request: Request,
    next: Next,
) -> Response {
    let (parts, body) = request.into_parts();
    let body = axum::body::to_bytes(body, 1 << 20).await.unwrap();
    let mut rest = std::pin::pin!(next.run(Request::from_parts(parts, Body::from(body))));
    std::future::poll_fn(move |cx| {
        let polled = rest.as_mut().poll(cx);
        if polled.is_pending() {
            let _ = parked.send(());
        }
        polled
    })
    .await
}

#[derive(Clone, Copy)]
enum Queued {
    Pair,
    Probe,
}

/// Issue #106: a request queued behind other store work is judged at the time its store work
/// runs, not when it arrived. Another task holds the store; once the request has submitted its
/// own store work the clock passes `deadline` and the store is released. A clock read made before
/// queueing still sees [`T0`] and lets the request through.
async fn queued_request_is_judged_after(what: Queued, tag: &str, deadline: i64) {
    let (parked_tx, mut parked) = unbounded_channel();
    let hub = Hub::start_with(tag, Some(parked_tx)).await;
    let (_, bearer) = hub.pair().await;
    let code = hub.invite();

    let (held_tx, held_rx) = tokio::sync::oneshot::channel();
    let (go_tx, go_rx) = std::sync::mpsc::channel::<()>();
    let holder = hub.state.clone();
    let hold = tokio::spawn(async move {
        holder
            .with_store(move |_| {
                held_tx.send(()).unwrap();
                go_rx.recv_timeout(Duration::from_secs(20)).unwrap();
                Ok(())
            })
            .await
            .unwrap();
    });
    held_rx.await.unwrap();
    // The set-up requests waited too.
    while parked.try_recv().is_ok() {}

    let request = async {
        match what {
            Queued::Pair => {
                hub.send("POST", "/v1/pair", None, &pair_body(&code))
                    .await
                    .status
            }
            Queued::Probe => hub.probe(&bearer).await,
        }
    };
    let release = async {
        tokio::time::timeout(Duration::from_secs(10), parked.recv())
            .await
            .expect("the request never queued its store work")
            .unwrap();
        hub.set_time(deadline);
        go_tx.send(()).unwrap();
    };
    let (status, ()) = tokio::join!(request, release);
    hold.await.unwrap();
    assert_eq!(status, 401, "judged at the time it arrived");
}

#[tokio::test]
async fn auth_invitation_expiry_is_judged_when_the_store_work_runs() {
    queued_request_is_judged_after(Queued::Pair, "queued-pair", T0 + 3_600_000).await;
}

#[tokio::test]
async fn auth_bearer_expiry_is_judged_when_the_store_work_runs() {
    queued_request_is_judged_after(Queued::Probe, "queued-probe", T0 + 30 * DAY).await;
}

fn stored_expiry(hub: &Hub, bearer: &str) -> i64 {
    hub.db()
        .query_row(
            "SELECT expires_ms FROM devices WHERE bearer_hash = ?1",
            [token::sha256(bearer.as_bytes()).as_slice()],
            |r| r.get(0),
        )
        .unwrap()
}

/// Review residual: cached reads close together are not each a synchronous expiry write.
#[tokio::test]
async fn auth_repeated_use_does_not_write_the_expiry_each_time() {
    let hub = Hub::start("slide-writes").await;
    let (_, bearer) = hub.pair().await;
    let paired = stored_expiry(&hub, &bearer);
    assert_eq!(paired, T0 + 30 * DAY);

    // Within the step the stored expiry stays put, however many requests arrive.
    for minute in 1..=5 {
        hub.set_time(T0 + minute * 60_000);
        assert_eq!(hub.probe(&bearer).await, 404);
    }
    assert_eq!(
        stored_expiry(&hub, &bearer),
        paired,
        "a burst wrote the expiry"
    );

    // Past the step the next use slides it, to thirty days from that use.
    let later = T0 + 2 * 3_600_000;
    hub.set_time(later);
    assert_eq!(hub.probe(&bearer).await, 404);
    assert_eq!(stored_expiry(&hub, &bearer), later + 30 * DAY);
}

/// F-019: a slide that cannot be written (another writer holds the database, a full disk) leaves
/// the bearer valid and the read answered, without waiting for the writer.
#[tokio::test]
async fn auth_a_failed_expiry_slide_does_not_refuse_the_request() {
    let hub = Hub::start("slide-busy").await;
    let (_, bearer) = hub.pair().await;
    let paired = stored_expiry(&hub, &bearer);
    let later = T0 + 2 * 3_600_000;
    hub.set_time(later);

    let writer = hub.db();
    writer.execute_batch("BEGIN IMMEDIATE").unwrap();
    let started = std::time::Instant::now();
    let read = hub
        .send(
            "GET",
            "/v1/days?from=2026-06-01&to=2026-06-30",
            Some(&bearer),
            "",
        )
        .await;
    let waited = started.elapsed();
    writer.execute_batch("ROLLBACK").unwrap();
    assert_eq!(read.status, 200, "{}", read.raw);
    assert!(
        waited < std::time::Duration::from_secs(4),
        "waited {waited:?}"
    );
    assert_eq!(stored_expiry(&hub, &bearer), paired);

    // The next use writes it.
    assert_eq!(hub.probe(&bearer).await, 404);
    assert_eq!(stored_expiry(&hub, &bearer), later + 30 * DAY);
}

/// F-210: a rotation while the hub's clock is far behind keeps the later expiry the pairing had.
#[tokio::test]
async fn auth_rotation_under_a_late_clock_keeps_the_expiry() {
    let hub = Hub::start("rotate-late-clock").await;
    let (_, bearer) = hub.pair().await;
    hub.set_time(T0 - 40 * DAY);
    let rotated = hub.rotate(&bearer).await;
    assert_eq!(rotated.status, 200, "{}", rotated.raw);
    let successor = rotated.field("token");
    assert_ne!(successor, bearer);
    assert_eq!(rotated.field("expires_at"), "2026-07-14T11:00:00Z");
    hub.set_time(T0);
    assert_eq!(hub.probe(&successor).await, 404);
}

/// Review residual: a revoke acts only while the bearer it was called with still holds, even if
/// a rotation ended that bearer after the middleware had admitted the request.
#[tokio::test]
async fn auth_revoke_rechecks_the_bearer_it_was_admitted_with() {
    let hub = Hub::start("revoke-recheck").await;
    let (id, b0) = hub.pair().await;
    let h0 = token::sha256(b0.as_bytes());
    let b1 = hub.rotate(&b0).await.field("token");
    let b2 = hub.rotate(&b1).await.field("token");
    let h2 = token::sha256(b2.as_bytes());
    let revoked_ms = |hub: &Hub| -> Option<i64> {
        hub.db()
            .query_row(
                "SELECT revoked_ms FROM devices WHERE device_id = ?1",
                [&id],
                |r| r.get(0),
            )
            .unwrap()
    };
    // b0 is two rotations back: no longer a bearer, so it cannot revoke the pairing.
    assert!(!hub::store::auth::revoke_bearer(&hub.db(), &id, &h0, T0).unwrap());
    assert_eq!(revoked_ms(&hub), None);
    // Another device's id with a valid bearer does not match either.
    assert!(!hub::store::auth::revoke_bearer(&hub.db(), "other-device", &h2, T0).unwrap());
    // After the bearer's expiry it cannot revoke either.
    assert!(!hub::store::auth::revoke_bearer(&hub.db(), &id, &h2, T0 + 400 * DAY).unwrap());
    assert_eq!(revoked_ms(&hub), None);
    // The current bearer can.
    assert!(hub::store::auth::revoke_bearer(&hub.db(), &id, &h2, T0).unwrap());
    assert_eq!(revoked_ms(&hub), Some(T0));
    assert!(!hub::store::auth::revoke_bearer(&hub.db(), &id, &h2, T0).unwrap());
}

/// Review residual: a refused pairing body is not echoed back in the diagnostic.
#[tokio::test]
async fn auth_pair_diagnostic_does_not_echo_the_caller() {
    let hub = Hub::start("pair-echo").await;
    let loud = "zzz".repeat(100);
    for body in [
        format!(r#"{{"code":"x","device_name":"n","{loud}":1}}"#),
        format!(r#"{{"code":"x","device_name":{{"{loud}":1}}}}"#),
    ] {
        let reply = hub.send("POST", "/v1/pair", None, &body).await;
        reply.assert_error(400, "invalid_body");
        assert!(!reply.body.contains("zzz"), "{}", reply.body);
        assert!(reply.body.len() < 300, "{}", reply.body.len());
    }
}
