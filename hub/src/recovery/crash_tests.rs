//! Synthetic crash injection across one managed revision's publication window (FIX-DEC-HUB-M2).
//! Every case ends with the hub serving, the history exact and a same-operation-ID retry that
//! returns the original receipt (committed) or a new acceptance (aborted).

use std::ffi::OsString;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::http::{HeaderMap, HeaderName, HeaderValue, Request, StatusCode};
use rusqlite::Connection;
use serde_json::{Value, json};
use tower::ServiceExt;

use super::witness::fault::{self, Mode, Step};
use super::witness::{Settlement, Witness};
use super::{Journal, RecordState};
use crate::api::{ApiState, recovery_gate::RecoveryGate};
use crate::auth::token;
use crate::config::RecoveryConfig;
use crate::store::{Store, invitations};

pub(super) const NOW: i64 = 1_781_434_800_000;
pub(super) const FIRST: &str = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1276,51.5072]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-synthetic"}}]}"#;
pub(super) const SECOND: &str = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1280,51.5080]},"properties":{"timestamp":"2026-06-14T12:00:00Z","device_id":"phone-synthetic"}}]}"#;

pub(super) struct Fixture {
    pub(super) dir: PathBuf,
    pub(super) database: PathBuf,
    pub(super) recovery: RecoveryConfig,
    pub(super) invitation: String,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

pub(super) fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

pub(super) fn fixture() -> Fixture {
    let dir = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-crash-{}", token::new_uuid()));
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
    Fixture {
        dir,
        database,
        recovery,
        invitation,
    }
}

pub(super) fn app(f: &Fixture) -> axum::Router {
    crate::api::managed_router(
        ApiState::with_clock(f.database.clone(), Arc::new(|| NOW)),
        gate(f),
    )
}

pub(super) fn gate(f: &Fixture) -> RecoveryGate {
    RecoveryGate::new(f.database.clone(), f.recovery.clone())
}

pub(super) async fn send(
    app: &axum::Router,
    method: &str,
    path: &str,
    headers: &HeaderMap,
    body: &str,
) -> (StatusCode, Value) {
    let mut request = Request::builder()
        .method(method)
        .uri(path)
        .body(Body::from(body.to_owned()))
        .unwrap();
    *request.headers_mut() = headers.clone();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    let json = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, json)
}

pub(super) fn header_map(values: &[(&str, &str)]) -> HeaderMap {
    let mut headers = HeaderMap::new();
    for (name, value) in values {
        headers.insert(
            HeaderName::from_bytes(name.as_bytes()).unwrap(),
            HeaderValue::from_str(value).unwrap(),
        );
    }
    headers
}

/// Pair a synthetic client and return its recovery-aware headers.
pub(super) async fn client(app: &axum::Router, f: &Fixture) -> HeaderMap {
    let mut request = Request::builder()
        .method("POST")
        .uri("/v1/pair")
        .body(Body::from(
            json!({"code": f.invitation, "device_name": "synthetic client"}).to_string(),
        ))
        .unwrap();
    *request.headers_mut() = header_map(&[("Trackex-Recovery", "1")]);
    let response = app.clone().oneshot(request).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let identity = response.headers()["Trackex-Recovery-Id"]
        .to_str()
        .unwrap()
        .to_owned();
    let generation = response.headers()["Trackex-Restore-Generation"]
        .to_str()
        .unwrap()
        .to_owned();
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    let body: Value = serde_json::from_slice(&bytes).unwrap();
    header_map(&[
        (
            "Authorization",
            &format!("Bearer {}", body["token"].as_str().unwrap()),
        ),
        ("Trackex-Recovery", "1"),
        ("Trackex-Recovery-Id", &identity),
        ("Trackex-Restore-Generation", &generation),
    ])
}

pub(super) async fn ingest(
    app: &axum::Router,
    auth: &HeaderMap,
    operation: &str,
    payload: &str,
) -> (StatusCode, Value) {
    let mut headers = auth.clone();
    headers.insert(
        "Trackex-Operation-Id",
        HeaderValue::from_str(operation).unwrap(),
    );
    send(app, "POST", "/v1/ingest/overland", &headers, payload).await
}

pub(super) async fn revision(app: &axum::Router, auth: &HeaderMap) -> Option<u64> {
    let (status, body) = send(app, "GET", "/v1/history/status", auth, "").await;
    (status == StatusCode::OK).then(|| body["revision"].as_u64().unwrap())
}

pub(super) fn states(f: &Fixture) -> Vec<&'static str> {
    let journal: Journal =
        serde_json::from_slice(&std::fs::read(f.recovery.journal.join("journal.json")).unwrap())
            .unwrap();
    journal
        .records
        .iter()
        .map(|record| match record.state {
            RecordState::Committed => "C",
            RecordState::Prepared => "P",
            RecordState::Aborted => "A",
        })
        .collect()
}

pub(super) fn point_times(f: &Fixture) -> Vec<i64> {
    let conn = Connection::open(&f.database).unwrap();
    let mut statement = conn
        .prepare("SELECT ts_ms FROM points ORDER BY ts_ms")
        .unwrap();
    statement
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

pub(super) fn commits(step: Step) -> bool {
    matches!(
        step,
        Step::BeforeDatabaseSync | Step::BeforeJournalCommit | Step::BeforeSettledAuthority
    )
}

pub(super) const STEPS: [Step; 7] = [
    Step::BeforeJournalPrepare,
    Step::BeforeJournalReplica,
    Step::BeforeSqliteCommit,
    Step::SqliteCommit,
    Step::BeforeDatabaseSync,
    Step::BeforeJournalCommit,
    Step::BeforeSettledAuthority,
];

/// One interrupted ingest. A crash is followed by a restart, which settles at service start; a
/// failure is settled by the writer itself and the same process keeps serving.
async fn interrupted_ingest(step: Step, mode: Mode) {
    let f = fixture();
    let first_app = app(&f);
    let auth = client(&first_app, &f).await;
    let (status, body) = ingest(&first_app, &auth, "input-first", FIRST).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["applied_revision"], 1);
    let committed = commits(step);

    fault::arm(&f.database, step, mode);
    let (status, body) = ingest(&first_app, &auth, "input-crash", SECOND).await;
    let app = match mode {
        Mode::Crash => {
            assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{step:?}: {body}");
            drop(first_app);
            // Restart: the service settles before serving.
            let settled = gate(&f).settle_interrupted().unwrap();
            match settled {
                Some(Settlement::Committed(head)) if committed => assert_eq!(head.revision, 2),
                Some(Settlement::Aborted(head)) if !committed => assert_eq!(head.revision, 1),
                other => panic!("{step:?}: unexpected settlement {other:?}"),
            }
            app(&f)
        }
        Mode::Fail => {
            if committed {
                assert_eq!(status, StatusCode::OK, "{step:?}: {body}");
                assert_eq!(body["applied_revision"], 2);
            } else {
                assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{step:?}: {body}");
            }
            first_app
        }
    };

    // Serving again, at exactly the settled revision and history.
    let expected_revision = if committed { 2 } else { 1 };
    assert_eq!(
        revision(&app, &auth).await,
        Some(expected_revision),
        "{step:?} {mode:?}"
    );
    let receipt = send(&app, "GET", "/v1/history/inputs/input-crash", &auth, "").await;
    // FIRST is at NOW (11:00Z) and SECOND an hour later.
    let (first_ts, second_ts) = (NOW, NOW + 3_600_000);
    if committed {
        assert_eq!(receipt.0, StatusCode::OK, "{step:?}");
        assert_eq!(receipt.1["revision"], 2);
        assert_eq!(point_times(&f), vec![first_ts, second_ts]);
        assert_eq!(states(&f), ["C", "P", "C", "P", "C"]);
    } else {
        assert_eq!(receipt.0, StatusCode::NOT_FOUND, "{step:?}");
        assert_eq!(point_times(&f), vec![first_ts]);
        assert_eq!(states(&f), ["C", "P", "C", "P", "A"]);
    }

    // The same operation ID: the original receipt, or a fresh acceptance after an abort.
    let (status, body) = ingest(&app, &auth, "input-crash", SECOND).await;
    assert_eq!(status, StatusCode::OK, "{step:?} {mode:?}: {body}");
    assert_eq!(body["receipt_id"], "input-crash");
    assert_eq!(body["applied_revision"], 2);
    assert_eq!(body["added"], 1);
    assert_eq!(revision(&app, &auth).await, Some(2));
    assert_eq!(point_times(&f), vec![first_ts, second_ts]);
    if committed {
        assert_eq!(states(&f), ["C", "P", "C", "P", "C"]);
    } else {
        assert_eq!(states(&f), ["C", "P", "C", "P", "A", "P", "C"]);
    }
    // The history keeps advancing normally afterwards.
    let (status, body) = ingest(&app, &auth, "input-after", FIRST).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["applied_revision"], 3);
    assert_eq!(body["added"], 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn crash_at_each_step_settles_at_start_and_retries_exactly() {
    for step in STEPS {
        interrupted_ingest(step, Mode::Crash).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn failure_at_each_step_settles_in_process_and_retries_exactly() {
    for step in STEPS {
        interrupted_ingest(step, Mode::Fail).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn running_hub_settles_a_crashed_writer_at_the_next_request() {
    for step in [Step::BeforeSqliteCommit, Step::BeforeSettledAuthority] {
        let f = fixture();
        let app = app(&f);
        let auth = client(&app, &f).await;
        fault::arm(&f.database, step, Mode::Crash);
        let (status, _) = ingest(&app, &auth, "input-crash", SECOND).await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
        let expected = if commits(step) { 1 } else { 0 };
        assert_eq!(revision(&app, &auth).await, Some(expected), "{step:?}");
        let (status, body) = ingest(&app, &auth, "input-crash", SECOND).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["applied_revision"], 1);
    }
}

/// Integration of M1 and M2: an interrupted revision is settled only after a bearer is
/// recognised, and the abort is proved again by a full scan instead of reusing a cached proof.
#[tokio::test(flavor = "multi_thread")]
async fn an_abort_is_settled_only_after_bearer_recognition_and_proved_again_in_full() {
    let f = fixture();
    let gate = gate(&f);
    let app = crate::api::managed_router(
        ApiState::with_clock(f.database.clone(), Arc::new(|| NOW)),
        gate.clone(),
    );
    let auth = client(&app, &f).await;
    assert_eq!(revision(&app, &auth).await, Some(0));
    fault::arm(&f.database, Step::BeforeSqliteCommit, Mode::Crash);
    let (status, _) = ingest(&app, &auth, "input-crash", SECOND).await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(states(&f), ["C", "P"]);
    let (_, scans) = gate.proof_counts();

    // No bearer, an unknown bearer and readiness: refused or held, and nothing is settled.
    let mut anonymous = auth.clone();
    anonymous.remove("Authorization");
    let (status, _) = send(&app, "GET", "/v1/history/status", &anonymous, "").await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let mut unknown = auth.clone();
    unknown.insert(
        "Authorization",
        HeaderValue::from_static("Bearer not-a-paired-device-token"),
    );
    let (status, _) = send(&app, "GET", "/v1/history/status", &unknown, "").await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert!(!gate.ready().await);
    assert_eq!(states(&f), ["C", "P"]);
    assert_eq!(gate.proof_counts().1, scans);

    // A recognised bearer settles by abort, and the predecessor is scanned again in full.
    assert_eq!(revision(&app, &auth).await, Some(0));
    assert_eq!(states(&f), ["C", "P", "A"]);
    let after = gate.proof_counts().1;
    assert!(after > scans);
    assert!(gate.ready().await);
    assert_eq!(revision(&app, &auth).await, Some(0));
    assert_eq!(gate.proof_counts().1, after, "the fresh proof is reused");

    let (status, body) = ingest(&app, &auth, "input-crash", SECOND).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["applied_revision"], 1);
    assert_eq!(states(&f), ["C", "P", "A", "P", "C"]);
    assert_eq!(revision(&app, &auth).await, Some(1));
    assert_eq!(gate.proof_counts().1, after, "a writer refills the cache");
}

/// Crash a day deletion directly through the witness and return the fixture at that point.
fn crashed_delete(step: Step) -> Fixture {
    let f = fixture();
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    witness
        .delete_day(&mut conn, "delete-first", "2026-06-13")
        .unwrap();
    fault::arm(&f.database, step, Mode::Crash);
    assert!(
        witness
            .delete_day(&mut conn, "delete-crash", "2026-06-14")
            .is_err()
    );
    f
}

pub(super) fn cli(f: &Fixture, command: &[&str]) -> Result<(), crate::cli::CliError> {
    let config = f.dir.join("config.toml");
    if !config.exists() {
        std::fs::write(
            &config,
            format!(
                "bind = '127.0.0.1:8443'\ndatabase = {:?}\n[recovery]\nauthority = {:?}\njournal = {:?}\ndeltas = {:?}\n",
                f.database, f.recovery.authority, f.recovery.journal, f.recovery.deltas
            ),
        )
        .unwrap();
    }
    let mut args = vec![
        OsString::from("--config"),
        config.into_os_string(),
        OsString::from("recovery"),
    ];
    args.extend(command.iter().map(OsString::from));
    crate::cli::run(&crate::cli::parse(args).unwrap())
}

#[test]
fn offline_abort_prepare_proves_the_predecessor_and_replays_after_it() {
    let f = crashed_delete(Step::BeforeSqliteCommit);
    let output = f.dir.join("output");
    private_dir(&output);
    // The predecessor alone cannot be settled as a commit.
    assert!(cli(&f, &["settle"]).is_err());
    assert!(cli(&f, &["status"]).is_err());
    cli(&f, &["abort-prepare"]).unwrap();
    // Idempotent hold: nothing pending any more.
    assert!(cli(&f, &["abort-prepare"]).is_err());
    cli(&f, &["status"]).unwrap();
    assert_eq!(states(&f), ["C", "P", "C", "P", "A"]);
    // A snapshot on the abort record stages, and so does one before it with a later retry.
    let output_text = output.to_str().unwrap().to_owned();
    cli(&f, &["snapshot", &output_text, "after-abort"]).unwrap();
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    let retry = witness
        .delete_day(&mut conn, "delete-crash", "2026-06-14")
        .unwrap();
    assert_eq!(retry.revision, 2);
    drop(witness);
    drop(conn);
    let stages = f.dir.join("stages");
    private_dir(&stages);
    let package = output.join("after-abort");
    cli(
        &f,
        &[
            "stage",
            package.to_str().unwrap(),
            stages.to_str().unwrap(),
            "replayed",
        ],
    )
    .unwrap();
    assert!(stages.join("replayed/staged.sqlite").is_file());
}

#[test]
fn abort_and_settle_stay_closed_when_proofs_do_not_match() {
    // SQLite committed the prepare: abort refuses, settle finishes it.
    let f = crashed_delete(Step::BeforeJournalCommit);
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    assert!(witness.abort_prepare(&mut conn).is_err());
    assert!(matches!(
        witness.settle_interrupted(&mut conn, &f.recovery.deltas),
        Ok(Some(Settlement::Committed(_)))
    ));
    drop((witness, conn, f));

    // The predecessor marker survives but the history changed outside the witness: held.
    let f = crashed_delete(Step::BeforeSqliteCommit);
    let mut conn = Connection::open(&f.database).unwrap();
    conn.execute(
        "INSERT INTO deleted_keys VALUES ('synthetic', 7, 'phone')",
        [],
    )
    .unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    assert!(witness.abort_prepare(&mut conn).is_err());
    assert!(
        witness
            .settle_interrupted(&mut conn, &f.recovery.deltas)
            .is_err()
    );
    drop(witness);
    assert!(gate(&f).settle_interrupted().is_err());
    assert_eq!(states(&f), ["C", "P", "C", "P"]);

    // A marker that is neither predecessor nor prepare: held.
    conn.execute(
        "DELETE FROM deleted_keys WHERE device_id = 'synthetic' AND ts_ms = 7",
        [],
    )
    .unwrap();
    conn.execute("UPDATE recovery_state SET revision = 5", [])
        .unwrap();
    assert!(gate(&f).settle_interrupted().is_err());
    conn.execute("UPDATE recovery_state SET revision = 1", [])
        .unwrap();

    // A forked journal tail after the prepare: held.
    let path = f.recovery.journal.join("journal.json");
    let original = std::fs::read(&path).unwrap();
    let mut journal: Journal = serde_json::from_slice(&original).unwrap();
    let mut fork = journal.records[1].clone();
    fork.predecessor = Some(super::record_hash(journal.records.last().unwrap()));
    journal.records.push(fork);
    std::fs::write(&path, serde_json::to_vec(&journal).unwrap()).unwrap();
    assert!(gate(&f).settle_interrupted().is_err());
    std::fs::write(&path, original).unwrap();

    // With the proofs restored, the abort goes through and the hub admits again.
    assert!(matches!(
        gate(&f).settle_interrupted(),
        Ok(Some(Settlement::Aborted(_)))
    ));
    let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    assert_eq!(witness.read(&mut conn).unwrap().revision, 1);
}

#[test]
fn a_forged_abort_record_is_an_invalid_chain() {
    let f = crashed_delete(Step::BeforeSqliteCommit);
    assert!(matches!(
        gate(&f).settle_interrupted(),
        Ok(Some(Settlement::Aborted(_)))
    ));
    let bytes = std::fs::read(f.recovery.journal.join("journal.json")).unwrap();
    let authority: Value = serde_json::from_slice(
        &std::fs::read(f.recovery.authority.join("authority.json")).unwrap(),
    )
    .unwrap();
    let head: super::TrustedHead = serde_json::from_value(authority["head"].clone()).unwrap();
    assert!(super::verify_journal(Some(&head), Some(&bytes)).is_ok());
    // An abort that claims a different revision or digest, or carries a receipt, is refused.
    let journal: Journal = serde_json::from_slice(&bytes).unwrap();
    let receipt = journal.records[3].deletion_receipt.clone();
    assert!(receipt.is_some());
    for tamper in 0..3 {
        let mut forged = journal.clone();
        let abort = forged.records.last_mut().unwrap();
        match tamper {
            0 => abort.revision += 1,
            1 => abort.digest = "0".repeat(64),
            _ => abort.deletion_receipt = receipt.clone(),
        }
        let mut forged_head = head.clone();
        let hash = super::record_hash(forged.records.last().unwrap());
        forged_head.committed_hash = hash.clone();
        forged_head.journal_tip = hash;
        forged_head.revision = forged.records.last().unwrap().revision;
        let forged_bytes = serde_json::to_vec(&forged).unwrap();
        assert_eq!(
            super::verify_journal(Some(&forged_head), Some(&forged_bytes)).unwrap_err(),
            super::Held::InvalidChain,
            "tamper {tamper}"
        );
    }
}

/// Issue 271: settling an interrupted managed delete at service start checkpoints and truncates
/// the WAL, so the deleted rows' frames do not linger in it.
#[test]
fn settling_an_interrupted_delete_truncates_the_wal() {
    let f = fixture();
    // An open reader keeps the WAL file when the deleting connection closes.
    let keep = Connection::open(&f.database).unwrap();
    keep.query_row("SELECT count(*) FROM sqlite_master", [], |row| {
        row.get::<_, i64>(0)
    })
    .unwrap();
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    witness
        .delete_day(&mut conn, "delete-first", "2026-06-13")
        .unwrap();
    fault::arm(&f.database, Step::BeforeJournalCommit, Mode::Crash);
    assert!(
        witness
            .delete_day(&mut conn, "delete-crash", "2026-06-14")
            .is_err()
    );
    drop((witness, conn));
    let mut wal = f.database.clone().into_os_string();
    wal.push("-wal");
    let wal = PathBuf::from(wal);
    assert!(std::fs::metadata(&wal).unwrap().len() > 0);
    assert!(matches!(
        gate(&f).settle_interrupted(),
        Ok(Some(Settlement::Committed(_)))
    ));
    assert_eq!(std::fs::metadata(&wal).unwrap().len(), 0);
    drop(keep);
}

/// Whether `needle` is in the file. The database must be readable; only the log may be absent.
fn holds(database: &Path, suffix: &str, needle: &[u8]) -> bool {
    let mut path = database.as_os_str().to_owned();
    path.push(suffix);
    match std::fs::read(&path) {
        Ok(bytes) => bytes.windows(needle.len()).any(|w| w == needle),
        Err(e) if suffix == "-wal" && e.kind() == std::io::ErrorKind::NotFound => false,
        Err(e) => panic!(
            "cannot read the database file with suffix {suffix:?}: {:?}",
            e.kind()
        ),
    }
}

/// As `settling_an_interrupted_delete_truncates_the_wal`, with stored points to remove: after
/// recovery and replay they are neither rows nor bytes, and the other day's point survives.
#[tokio::test(flavor = "multi_thread")]
async fn settling_an_interrupted_delete_of_stored_points_leaves_none_behind() {
    const PAYLOAD: &str = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[10.987654321,50.123456789]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-synthetic"}},{"type":"Feature","geometry":{"type":"Point","coordinates":[10.987754321,50.123556789]},"properties":{"timestamp":"2026-06-14T11:00:20Z","device_id":"phone-synthetic"}},{"type":"Feature","geometry":{"type":"Point","coordinates":[10.5,50.5]},"properties":{"timestamp":"2026-06-12T11:00:00Z","device_id":"phone-synthetic"}}]}"#;
    let needles = [
        50.123_456_789_f64.to_be_bytes(),
        10.987_654_321_f64.to_be_bytes(),
        50.123_556_789_f64.to_be_bytes(),
        10.987_754_321_f64.to_be_bytes(),
    ];
    let unrelated = NOW - 2 * 86_400_000;
    let f = fixture();
    // An open reader keeps the WAL file when the writing connections close.
    let keep = Connection::open(&f.database).unwrap();
    keep.query_row("SELECT count(*) FROM sqlite_master", [], |row| {
        row.get::<_, i64>(0)
    })
    .unwrap();
    let first_app = app(&f);
    let auth = client(&first_app, &f).await;
    let (status, body) = ingest(&first_app, &auth, "input-first", PAYLOAD).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["added"], 3);
    drop(first_app);
    for needle in &needles {
        assert!(
            holds(&f.database, "", needle) || holds(&f.database, "-wal", needle),
            "the fixture must hold the point"
        );
    }

    // The store's own connection, so that the deletion overwrites what it removes.
    let mut store = Store::open(&f.database).unwrap();
    let mut witness =
        Witness::lock(&f.recovery.authority, &f.recovery.journal, store.conn()).unwrap();
    fault::arm(&f.database, Step::BeforeJournalCommit, Mode::Crash);
    assert!(
        witness
            .delete_day(store.conn_mut(), "delete-crash", "2026-06-14")
            .is_err()
    );
    drop((witness, store));
    assert!(matches!(
        gate(&f).settle_interrupted(),
        Ok(Some(Settlement::Committed(_)))
    ));
    let assert_gone = |when: &str| {
        assert_eq!(point_times(&f), vec![unrelated], "{when}");
        for needle in &needles {
            assert!(!holds(&f.database, "", needle), "{when}: in the database");
            assert!(!holds(&f.database, "-wal", needle), "{when}: in the WAL");
        }
    };
    let wal = f.database.with_file_name("history.sqlite-wal");
    assert_eq!(std::fs::metadata(&wal).unwrap().len(), 0);
    assert_gone("after recovery");

    // The deletion's retry returns its receipt, and the input sent again restores nothing.
    let mut store = Store::open(&f.database).unwrap();
    let mut witness =
        Witness::lock(&f.recovery.authority, &f.recovery.journal, store.conn()).unwrap();
    let receipt = witness
        .delete_day(store.conn_mut(), "delete-crash", "2026-06-14")
        .unwrap();
    assert_eq!((receipt.revision, receipt.removed.len()), (2, 2));
    drop((witness, store));
    let app = app(&f);
    let (status, body) = ingest(&app, &auth, "input-replay", PAYLOAD).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["added"], 0);
    assert_eq!(body["dropped_deleted"], 2);
    assert_gone("after replay");
    drop(keep);
}
