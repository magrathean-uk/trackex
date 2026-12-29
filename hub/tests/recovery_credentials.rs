//! Managed credential record writes (review 1209, HUB-03): a pairing or revocation whose
//! independent record cannot be raised is not acknowledged, and a cancelled request keeps the
//! witness lock until its record write ends. These tests set the process-wide write hook, so they
//! live in their own binary and run as one test.
#![cfg(unix)]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, PoisonError, mpsc};
use std::time::{Duration, Instant};

use axum::body::Body;
use axum::http::{HeaderMap, HeaderName, HeaderValue, Request, StatusCode};
use hub::api::{ApiState, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::credentials;
use hub::recovery::witness::Witness;
use hub::store::{Store, invitations};
use rusqlite::Connection;
use serde_json::{Value, json};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;

struct Fixture {
    dir: PathBuf,
    database: PathBuf,
    recovery: RecoveryConfig,
    invitations: Vec<String>,
}

fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;

    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

fn fixture() -> Fixture {
    let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "trackex-recovery-credentials-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    private_dir(&dir);
    let [authority, journal, deltas] = ["authority", "journal", "deltas"].map(|name| {
        let path = dir.join(name);
        private_dir(&path);
        path.canonicalize().unwrap()
    });
    let database = journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &conn).unwrap();
    witness.enrol_fresh(&mut conn, true).unwrap();
    drop(witness);
    let invitations = (0..3)
        .map(|_| {
            let code = token::new_secret();
            invitations::insert_invitation(
                &conn,
                &token::sha256(code.as_bytes()),
                NOW,
                NOW + 3_600_000,
            )
            .unwrap();
            code
        })
        .collect();
    Fixture {
        dir,
        database,
        recovery: RecoveryConfig {
            authority,
            journal,
            deltas,
        },
        invitations,
    }
}

fn app(fixture: &Fixture) -> axum::Router {
    hub::api::managed_router(
        ApiState::with_clock(fixture.database.clone(), Arc::new(|| NOW)),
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

fn auth(bearer: &str) -> HeaderMap {
    headers(&[
        ("Authorization", &format!("Bearer {bearer}")),
        ("Trackex-Recovery", "1"),
    ])
}

async fn send(
    app: &axum::Router,
    method: &str,
    path: &str,
    h: HeaderMap,
    body: &str,
) -> (StatusCode, Value) {
    let mut request = Request::builder()
        .method(method)
        .uri(path)
        .body(Body::from(body.to_owned()))
        .unwrap();
    *request.headers_mut() = h;
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), 1_048_576)
        .await
        .unwrap();
    let json = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, json)
}

async fn pair(app: &axum::Router, code: &str) -> (StatusCode, Value) {
    send(
        app,
        "POST",
        "/v1/pair",
        headers(&[("Trackex-Recovery", "1")]),
        &json!({ "code": code, "device_name": "synthetic client" }).to_string(),
    )
    .await
}

fn set_hook(hook: Option<fn() -> Result<(), String>>) {
    *credentials::BEFORE_WRITE
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = hook;
}

fn failing() -> Result<(), String> {
    Err("injected credential record failure".into())
}

static PAUSED: AtomicBool = AtomicBool::new(false);
static RELEASED: AtomicBool = AtomicBool::new(false);

/// Parks the record write until it is released. The wait is bounded, so that a release which
/// never comes fails the write rather than leave a blocking thread that holds up runtime shutdown.
fn paused() -> Result<(), String> {
    PAUSED.store(true, Ordering::SeqCst);
    let deadline = Instant::now() + Duration::from_secs(60);
    while !RELEASED.load(Ordering::SeqCst) {
        if Instant::now() >= deadline {
            return Err("the paused record write was never released".into());
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    Ok(())
}

/// The installed pausing hook. Dropping it, also while a failed assertion unwinds, releases the
/// paused write and clears the hook.
struct Pause;

impl Pause {
    fn install() -> Self {
        PAUSED.store(false, Ordering::SeqCst);
        RELEASED.store(false, Ordering::SeqCst);
        set_hook(Some(paused));
        Self
    }

    fn release(&self) {
        RELEASED.store(true, Ordering::SeqCst);
    }
}

impl Drop for Pause {
    fn drop(&mut self) {
        self.release();
        set_hook(None);
    }
}

/// A failure between the pause and the release ends promptly: the unwinding test releases the
/// parked write, so its runtime can shut down well inside the pause's own bound.
fn a_failure_while_paused_releases_the_write() {
    let (ended, outcome) = mpsc::channel();
    std::thread::spawn(move || {
        let failed = std::panic::catch_unwind(|| {
            let runtime = tokio::runtime::Runtime::new().unwrap();
            runtime.block_on(async {
                let _pause = Pause::install();
                let hook = credentials::BEFORE_WRITE.lock().unwrap().unwrap();
                let (started, parked) = tokio::sync::oneshot::channel();
                tokio::task::spawn_blocking(move || {
                    started.send(()).unwrap();
                    hook()
                });
                parked.await.unwrap();
                panic!("forced failure while the record write is paused");
            })
        });
        ended.send(failed.is_err()).unwrap();
    });
    assert_eq!(
        outcome.recv_timeout(Duration::from_secs(20)),
        Ok(true),
        "a failure while the write was paused did not end promptly"
    );
    assert!(credentials::BEFORE_WRITE.lock().unwrap().is_none());
}

fn retired(fixture: &Fixture) -> i64 {
    let bytes = std::fs::read(fixture.recovery.authority.join(credentials::FILE)).unwrap();
    serde_json::from_slice::<Value>(&bytes).unwrap()["retired"]
        .as_i64()
        .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn credential_record_failures_and_cancellation() {
    // Run first and in this test, because the write hook is process-wide.
    a_failure_while_paused_releases_the_write();
    let fixture = fixture();
    let hub = app(&fixture);
    let (status, body) = pair(&hub, &fixture.invitations[0]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let first = body["token"].as_str().unwrap().to_owned();
    assert_eq!(retired(&fixture), 1);

    // A pairing whose record cannot be raised is not acknowledged and hands out no bearer.
    set_hook(Some(failing));
    let (status, body) = pair(&hub, &fixture.invitations[1]).await;
    set_hook(None);
    assert_ne!(status, StatusCode::OK, "{body}");
    assert!(body.get("token").is_none(), "{body}");

    // The next admission raises the record; then a revocation whose record cannot be raised is
    // not acknowledged either.
    let (status, _) = send(&hub, "GET", "/v1/history/status", auth(&first), "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(retired(&fixture), 2);
    let (status, body) = pair(&hub, &fixture.invitations[2]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let third = body["token"].as_str().unwrap().to_owned();
    assert_eq!(retired(&fixture), 3);
    set_hook(Some(failing));
    let (status, body) = send(&hub, "POST", "/v1/device/revoke", auth(&third), "").await;
    set_hook(None);
    assert_ne!(status, StatusCode::NO_CONTENT, "{body}");
    assert!(!status.is_success(), "{status}");
    let (status, _) = send(&hub, "GET", "/v1/history/status", auth(&first), "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(retired(&fixture), 4);

    // A rotation whose record cannot be raised is not acknowledged either: the new bearer is not
    // handed out. A retry with the replaced bearer raises the record and gets the successor.
    set_hook(Some(failing));
    let (status, body) = send(&hub, "POST", "/v1/device/rotate", auth(&first), "").await;
    set_hook(None);
    assert!(!status.is_success(), "{status} {body}");
    assert!(body.get("token").is_none(), "{body}");
    let (status, body) = send(&hub, "POST", "/v1/device/rotate", auth(&first), "").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let first = body["token"].as_str().unwrap().to_owned();
    assert_eq!(retired(&fixture), 4);

    // A revocation cancelled while its record write is pending keeps the witness lock until
    // that write ends, so no other writer runs beside it.
    let pause = Pause::install();
    let request = tokio::spawn({
        let hub = hub.clone();
        let first = first.clone();
        async move { send(&hub, "POST", "/v1/device/revoke", auth(&first), "").await }
    });
    let deadline = Instant::now() + Duration::from_secs(20);
    while !PAUSED.load(Ordering::SeqCst) {
        assert!(Instant::now() < deadline, "the record write never started");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    request.abort();
    let _ = request.await;
    let conn = Connection::open(&fixture.database).unwrap();
    assert!(
        Witness::lock(
            &fixture.recovery.authority,
            &fixture.recovery.journal,
            &conn
        )
        .is_err(),
        "the witness lock was released before the credential record was written"
    );
    pause.release();
    let deadline = Instant::now() + Duration::from_secs(20);
    let witness = loop {
        if let Ok(witness) = Witness::lock(
            &fixture.recovery.authority,
            &fixture.recovery.journal,
            &conn,
        ) {
            break witness;
        }
        assert!(Instant::now() < deadline, "the witness lock stayed held");
        tokio::time::sleep(Duration::from_millis(10)).await;
    };
    drop(pause);
    assert_eq!(retired(&fixture), 5);
    drop(witness);

    // A record write that hangs is bounded: the request fails with the error envelope, the
    // request serial and the witness lock are released, and the abandoned write never lands.
    let code = token::new_secret();
    invitations::insert_invitation(&conn, &token::sha256(code.as_bytes()), NOW, NOW + 3_600_000)
        .unwrap();
    let (status, body) = pair(&hub, &code).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let sixth = body["token"].as_str().unwrap().to_owned();
    let code = token::new_secret();
    invitations::insert_invitation(&conn, &token::sha256(code.as_bytes()), NOW, NOW + 3_600_000)
        .unwrap();
    let (status, body) = pair(&hub, &code).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let seventh = body["token"].as_str().unwrap().to_owned();
    let before = retired(&fixture);
    let bounded = hub::api::managed_router(
        ApiState::with_clock(fixture.database.clone(), Arc::new(|| NOW)),
        RecoveryGate::new(fixture.database.clone(), fixture.recovery.clone())
            .with_credential_write_limit(Duration::from_millis(300)),
    );
    let pause = Pause::install();
    let (status, body) = tokio::time::timeout(
        Duration::from_secs(20),
        send(&bounded, "POST", "/v1/device/revoke", auth(&sixth), ""),
    )
    .await
    .expect("the hung record write was not bounded");
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    assert!(
        body.get("error").is_some() || body.get("code").is_some(),
        "{body}"
    );
    assert!(
        PAUSED.load(Ordering::SeqCst),
        "the record write never started"
    );
    // The locks are free while the write is still hung.
    drop(
        Witness::lock(
            &fixture.recovery.authority,
            &fixture.recovery.journal,
            &conn,
        )
        .unwrap(),
    );
    pause.release();
    tokio::time::sleep(Duration::from_millis(500)).await;
    drop(pause);
    assert_eq!(retired(&fixture), before, "an abandoned write landed");
    // The next admission raises the record the abandoned write would have.
    let (status, _) = send(&bounded, "GET", "/v1/history/status", auth(&seventh), "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(retired(&fixture), before + 1);
    drop(hub);
    std::fs::remove_dir_all(&fixture.dir).unwrap();
}
