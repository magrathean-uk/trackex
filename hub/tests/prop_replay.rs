//! Property tests for managed ingest receipts and staged replay (W08, W09, W12): retrying an
//! operation ID returns the original receipt byte for byte; reusing it for another body is a
//! conflict that changes nothing; resubmitting an accepted body under a new ID adds nothing; the
//! receipt route answers only known IDs; and replaying the witnessed receipts over a restored
//! snapshot taken at any point is idempotent: two stages give the live logical state, and a
//! repeated stage into the same name is refused without touching the first.
//!
//! Synthetic temp-dir SQLite only. `PROPTEST_CASES` raises the case count; this test runs
//! `PROPTEST_CASES / 50` (at least the default) because each case enrols a witness.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::ApiState;
use hub::api::ingest::{WATCH_GAPS_PATH, parse_timestamp};
use hub::api::recovery_gate::RecoveryGate;
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::{self, replay, witness::Witness};
use hub::store::{Store, invitations};
use proptest::prelude::*;
use rusqlite::Connection;
use serde_json::{Map, Value, json};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;
const DEFAULT_CASES: u32 = 8;
const SLOTS: i64 = 10;
const BASE: &str = "2026-06-14T23:59:56Z";
const STREAMS: &[(&str, &str)] = &[
    ("phone-1", "phone"),
    ("watch-a", "watch"),
    ("watch-b", "watch"),
];

fn config() -> ProptestConfig {
    let mut c = ProptestConfig::default();
    c.cases = match std::env::var("PROPTEST_CASES")
        .ok()
        .and_then(|v| v.parse::<u32>().ok())
    {
        Some(n) => (n / 50).max(DEFAULT_CASES),
        None => DEFAULT_CASES,
    };
    c.failure_persistence = None;
    // Each case enrols a witness: bound shrinking so a failure reports in minutes.
    c.max_shrink_iters = 256;
    c
}

fn base_ms() -> i64 {
    parse_timestamp(BASE).unwrap().0
}

#[derive(Clone, Debug)]
struct Delivery {
    /// (stream, slot, explicit break)
    points: Vec<(usize, i64, bool)>,
    /// (Watch stream, after ms)
    gaps: Vec<(usize, i64)>,
}

impl Delivery {
    fn request(&self) -> (&'static str, String) {
        let locations: Vec<Value> = self
            .points
            .iter()
            .map(|&(stream, slot, brk)| {
                let (device, source) = STREAMS[stream];
                let mut p = Map::new();
                p.insert(
                    "timestamp".into(),
                    json!(hub::auth::iso_utc_ms(base_ms() + slot * 1000)),
                );
                p.insert("device_id".into(), json!(device));
                p.insert("trackex_source".into(), json!(source));
                if brk {
                    p.insert("trackex_break".into(), json!(true));
                }
                let lat = 51.5 + stream as f64 * 0.001 + slot as f64 * 0.0001;
                json!({"type": "Feature", "geometry": {"type": "Point", "coordinates": [-0.1, lat]}, "properties": p})
            })
            .collect();
        let mut body = json!({ "locations": locations });
        if self.gaps.is_empty() {
            return ("/v1/ingest/overland", body.to_string());
        }
        body["watch_privacy_gaps"] = Value::Array(
            self.gaps
                .iter()
                .map(|&(s, after)| json!({"device_id": STREAMS[s].0, "after_ms": after}))
                .collect(),
        );
        (WATCH_GAPS_PATH, body.to_string())
    }
}

fn delivery() -> impl Strategy<Value = Delivery> {
    (
        prop::collection::vec(
            (0..STREAMS.len(), 0..SLOTS, prop::bool::weighted(0.2)),
            0..6,
        ),
        prop::collection::vec(
            (
                1usize..3,
                0..SLOTS - 1,
                prop_oneof![Just(0i64), Just(500i64)],
                0..SLOTS,
            ),
            0..3,
        ),
    )
        .prop_filter_map("a body needs a point", |(mut points, markers)| {
            let mut gaps = Vec::new();
            for (stream, slot, sub, carrier) in markers {
                let gap = (stream, base_ms() + slot * 1000 + sub);
                if !gaps.contains(&gap) {
                    gaps.push(gap);
                }
                points.push((stream, (slot + 1 + carrier).min(SLOTS - 1), false));
            }
            (!points.is_empty()).then_some(Delivery { points, gaps })
        })
}

#[derive(Clone, Debug)]
enum Op {
    /// A new operation ID for delivery `.0`.
    Fresh(usize),
    /// Retry an accepted operation with its own body.
    Retry(prop::sample::Index),
    /// Send an accepted operation's body again under a new ID.
    Resubmit(prop::sample::Index),
    /// Reuse an accepted operation's ID for delivery `.1`.
    Reuse(prop::sample::Index, usize),
}

fn scenario() -> impl Strategy<Value = (Vec<Delivery>, Vec<Op>, prop::sample::Index, Vec<String>)> {
    prop::collection::vec(delivery(), 1..5).prop_flat_map(|deliveries| {
        let n = deliveries.len();
        let op = prop_oneof![
            4 => (0..n).prop_map(Op::Fresh),
            2 => any::<prop::sample::Index>().prop_map(Op::Retry),
            1 => any::<prop::sample::Index>().prop_map(Op::Resubmit),
            1 => (any::<prop::sample::Index>(), 0..n).prop_map(|(i, d)| Op::Reuse(i, d)),
        ];
        (
            Just(deliveries),
            prop::collection::vec(op, 1..10),
            any::<prop::sample::Index>(),
            prop::collection::vec("[A-Za-z0-9._~-]{1,70}|%2[Ff][a-z]{1,4}|op-[0-9]{1,2}", 0..4),
        )
    })
}

// ---- managed hub ----

struct Fixture {
    root: PathBuf,
    database: PathBuf,
    recovery: RecoveryConfig,
    out: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

fn fixture() -> (Fixture, String) {
    let root = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-prop-replay-{}", token::new_uuid()));
    private_dir(&root);
    let [authority, journal, deltas, out] =
        ["authority", "journal", "deltas", "out"].map(|d| root.join(d));
    for d in [&authority, &journal, &deltas, &out] {
        private_dir(d);
    }
    let database = journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &conn).unwrap();
    witness.enrol_fresh(&mut conn, true).unwrap();
    drop(witness);
    let code = token::new_secret();
    invitations::insert_invitation(&conn, &token::sha256(code.as_bytes()), NOW, NOW + 3_600_000)
        .unwrap();
    drop(conn);
    (
        Fixture {
            root,
            database,
            recovery: RecoveryConfig {
                authority,
                journal,
                deltas,
            },
            out,
        },
        code,
    )
}

fn app(f: &Fixture) -> axum::Router {
    hub::api::managed_router(
        ApiState::with_clock(f.database.clone(), Arc::new(|| NOW)),
        RecoveryGate::new(f.database.clone(), f.recovery.clone()),
    )
}

async fn send(
    app: &axum::Router,
    method: &str,
    path: &str,
    headers: &[(&str, String)],
    body: String,
) -> (StatusCode, Value) {
    let mut request = Request::builder().method(method).uri(path);
    for (k, v) in headers {
        request = request.header(*k, v);
    }
    let response = app
        .clone()
        .oneshot(request.body(Body::from(body)).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

struct Client {
    auth: Vec<(&'static str, String)>,
}

impl Client {
    async fn pair(app: &axum::Router, code: &str) -> Self {
        let request = Request::builder()
            .method("POST")
            .uri("/v1/pair")
            .header("Trackex-Recovery", "1")
            .body(Body::from(
                json!({"code": code, "device_name": "prop"}).to_string(),
            ))
            .unwrap();
        let response = app.clone().oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let header = |n: &str| response.headers()[n].to_str().unwrap().to_owned();
        let (identity, generation) = (
            header("Trackex-Recovery-Id"),
            header("Trackex-Restore-Generation"),
        );
        let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
            .await
            .unwrap();
        let body: Value = serde_json::from_slice(&bytes).unwrap();
        Self {
            auth: vec![
                (
                    "Authorization",
                    format!("Bearer {}", body["token"].as_str().unwrap()),
                ),
                ("Trackex-Recovery", "1".into()),
                ("Trackex-Recovery-Id", identity),
                ("Trackex-Restore-Generation", generation),
            ],
        }
    }

    async fn ingest(&self, app: &axum::Router, op: &str, d: &Delivery) -> (StatusCode, Value) {
        let (path, body) = d.request();
        let mut headers = self.auth.clone();
        headers.push(("Trackex-Operation-Id", op.to_owned()));
        send(app, "POST", path, &headers, body).await
    }

    async fn get(&self, app: &axum::Router, path: &str) -> (StatusCode, Value) {
        send(app, "GET", path, &self.auth, String::new()).await
    }
}

fn live_digest(db: &Path) -> String {
    recovery::logical_digest(&Connection::open(db).unwrap()).unwrap()
}

fn snapshot(f: &Fixture) -> PathBuf {
    let mut conn = Connection::open(&f.database).unwrap();
    let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    hub::backup::recovery::snapshot(&mut conn, &witness, &f.out, "base").unwrap()
}

async fn scenario_holds(
    deliveries: Vec<Delivery>,
    ops: Vec<Op>,
    snapshot_at: prop::sample::Index,
    probes: Vec<String>,
) -> Result<(), TestCaseError> {
    let (f, code) = fixture();
    let mut router = app(&f);
    let client = Client::pair(&router, &code).await;
    let snapshot_at = snapshot_at.index(ops.len() + 1);
    let mut package = None;
    // (operation ID, delivery, first reply)
    let mut accepted: Vec<(String, usize, Value)> = Vec::new();
    let mut next_id = 0;
    let mut fresh_id = || {
        next_id += 1;
        format!("op-{next_id}")
    };
    for (step, op) in ops.iter().enumerate() {
        if step == snapshot_at {
            drop(router);
            package = Some(snapshot(&f));
            router = app(&f);
        }
        match op {
            Op::Fresh(d) => {
                let id = fresh_id();
                let (status, reply) = client.ingest(&router, &id, &deliveries[*d]).await;
                prop_assert_eq!(status, StatusCode::OK, "{}", reply);
                prop_assert_eq!(&reply["receipt_id"], &json!(id));
                accepted.push((id, *d, reply));
            }
            Op::Retry(i) if !accepted.is_empty() => {
                let (id, d, first) = accepted[i.index(accepted.len())].clone();
                let (status, reply) = client.ingest(&router, &id, &deliveries[d]).await;
                prop_assert_eq!(status, StatusCode::OK, "{}", reply);
                prop_assert_eq!(&reply, &first, "retry of {} changed its receipt", id);
            }
            Op::Resubmit(i) if !accepted.is_empty() => {
                let (_, d, _) = accepted[i.index(accepted.len())].clone();
                let before = live_digest(&f.database);
                let id = fresh_id();
                let (status, reply) = client.ingest(&router, &id, &deliveries[d]).await;
                prop_assert_eq!(status, StatusCode::OK, "{}", reply);
                prop_assert_eq!(&reply["added"], &json!(0), "{}", reply);
                prop_assert_eq!(&reply["dropped_deleted"], &json!(0), "{}", reply);
                prop_assert_eq!(&reply["breaks"], &json!(0), "{}", reply);
                prop_assert_eq!(live_digest(&f.database), before);
                accepted.push((id, d, reply));
            }
            Op::Reuse(i, other) if !accepted.is_empty() => {
                let (id, d, _) = accepted[i.index(accepted.len())].clone();
                let (_, status_before) = client.get(&router, "/v1/history/status").await;
                let before = live_digest(&f.database);
                let (status, reply) = client.ingest(&router, &id, &deliveries[*other]).await;
                if deliveries[*other].request() == deliveries[d].request() {
                    prop_assert_eq!(status, StatusCode::OK, "{}", reply);
                } else {
                    prop_assert_eq!(status, StatusCode::CONFLICT, "{}", reply);
                    prop_assert_eq!(&reply["error"]["code"], "operation_id_reused");
                    let (_, status_after) = client.get(&router, "/v1/history/status").await;
                    prop_assert_eq!(status_after, status_before);
                    prop_assert_eq!(live_digest(&f.database), before);
                }
            }
            _ => {}
        }
    }
    if package.is_none() {
        drop(router);
        package = Some(snapshot(&f));
        router = app(&f);
    }
    let package = package.unwrap();

    // Receipts: every accepted ID reads back its own reply; any other non-empty ID is 404 (an
    // empty ID is not the receipt route, and the managed gate holds unknown routes with 503).
    for (id, _, reply) in &accepted {
        let (status, receipt) = client
            .get(&router, &format!("/v1/history/inputs/{id}"))
            .await;
        prop_assert_eq!(status, StatusCode::OK, "{}", receipt);
        prop_assert_eq!(&receipt["operation_id"], &reply["receipt_id"]);
        prop_assert_eq!(&receipt["revision"], &reply["applied_revision"]);
        for k in ["received", "added", "dropped_deleted", "breaks"] {
            prop_assert_eq!(&receipt[k], &reply[k], "{}", k);
        }
    }
    for probe in &probes {
        let (status, reply) = client
            .get(&router, &format!("/v1/history/inputs/{probe}"))
            .await;
        if accepted.iter().any(|(id, _, _)| id == probe) {
            prop_assert_eq!(status, StatusCode::OK, "{}", reply);
        } else {
            prop_assert_eq!(status, StatusCode::NOT_FOUND, "{}: {}", probe, reply);
        }
    }
    drop(router);

    // Staged replay from the snapshot is repeatable and lands on the live state.
    let live = live_digest(&f.database);
    let mut conn = Connection::open(&f.database).unwrap();
    let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    let (head, journal) = witness.proof(&mut conn).unwrap();
    let stage = |name: &str| {
        replay::stage_witnessed(&package, &head, &journal, &f.recovery.deltas, &f.out, name)
    };
    let a = stage("a").map_err(TestCaseError::fail)?;
    let b = stage("b").map_err(TestCaseError::fail)?;
    let a_bytes = std::fs::read(a.join("staged.sqlite")).unwrap();
    prop_assert!(stage("a").is_err(), "a second stage replaced the first");
    prop_assert_eq!(std::fs::read(a.join("staged.sqlite")).unwrap(), a_bytes);
    for staged in [&a, &b] {
        let mut copy = Connection::open(staged.join("staged.sqlite")).unwrap();
        recovery::admit(&mut copy, Some(&head), Some(&journal))
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(recovery::logical_digest(&copy).unwrap(), live.clone());
    }
    Ok(())
}

proptest! {
    #![proptest_config(config())]

    #[test]
    fn receipts_are_stable_and_staged_replay_is_idempotent(
        (deliveries, ops, snapshot_at, probes) in scenario()
    ) {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(scenario_holds(deliveries, ops, snapshot_at, probes))?;
    }
}

// ---- HUB-FUZZ-1: accepted floats must survive the witnessed delta ----

/// What the hub stores when a phone sends `x` (the ingest decoder's float parse).
fn as_stored(x: f64) -> f64 {
    serde_json::from_str(&serde_json::to_string(&x).unwrap()).unwrap()
}

fn delta_point(speed: f64, altitude: f64) -> hub::store::points::NewPoint {
    hub::store::points::NewPoint {
        device_id: "phone-1".into(),
        ts_ms: base_ms(),
        utc_offset_min: 0,
        lat: 51.5,
        lon: -0.1,
        altitude: Some(altitude),
        horizontal_accuracy: 5.0,
        speed,
        course: -1.0,
        source: hub::store::points::Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

fn delta_round_trip(sent: f64) -> Result<(), TestCaseError> {
    let stored = as_stored(sent);
    let delta = hub::api::ingest::InputDelta {
        points: vec![delta_point(stored.abs(), stored)],
        flags: vec![],
        watch_privacy_gaps: vec![],
    };
    let back: hub::api::ingest::InputDelta =
        serde_json::from_slice(&serde_json::to_vec(&delta).unwrap()).unwrap();
    prop_assert_eq!(
        back.points[0].speed.to_bits(),
        stored.abs().to_bits(),
        "speed {:e}",
        stored
    );
    prop_assert_eq!(
        back.points[0].altitude.unwrap().to_bits(),
        stored.to_bits(),
        "altitude {:e}",
        stored
    );
    Ok(())
}

fn float_config(default_cases: u32) -> ProptestConfig {
    let mut c = ProptestConfig::default();
    if std::env::var_os("PROPTEST_CASES").is_none() {
        c.cases = default_cases;
    }
    c.failure_persistence = None;
    c
}

proptest! {
    #![proptest_config(float_config(512))]

    /// Values a phone realistically sends (coordinates, speeds, altitudes, accuracies, courses
    /// with up to 17 significant digits) read back bit for bit from the private input delta.
    #[test]
    fn input_delta_round_trips_realistic_floats(
        sent in prop_oneof![-180.0f64..=180.0, 0.0f64..120.0, -500.0f64..9000.0, 0.0f64..360.0],
    ) {
        delta_round_trip(sent)?;
    }
}

proptest! {
    #![proptest_config(float_config(4096))]

    /// HUB-FUZZ-1 (high): any finite value the hub accepts must read back bit for bit from the
    /// private input delta that witnessed replay uses, or the replayed digest cannot match.
    /// Ignored until the hub parses floats exactly (serde_json `float_roundtrip`).
    #[test]
    #[ignore = "HUB-FUZZ-1: witnessed input delta does not round-trip every accepted float"]
    fn input_delta_round_trips_every_accepted_float(
        sent in any::<f64>().prop_filter("finite", |v| v.is_finite()),
    ) {
        delta_round_trip(sent)?;
    }
}

/// HUB-FUZZ-1 (high), end to end: a managed ingest the hub accepted and witnessed cannot be
/// replayed over a snapshot taken before it, so recovery from that snapshot is held at that
/// revision ("replayed digest mismatch"). The speed is a valid Overland value; the hub stores
/// 4.1990103566430582e-19, whose JSON text in the delta parses back to 4.1990103566430587e-19.
#[test]
#[ignore = "HUB-FUZZ-1: witnessed replay fails for an accepted speed value"]
fn witnessed_replay_accepts_every_stored_speed() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (f, code) = fixture();
        let router = app(&f);
        let client = Client::pair(&router, &code).await;
        drop(router);
        let package = snapshot(&f);
        let router = app(&f);
        let body = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[-0.1,51.5]},"properties":{"timestamp":"2026-06-14T11:00:00Z","device_id":"phone-1","trackex_source":"phone","speed":4.199010356643058e-19}}]}"#;
        let mut headers = client.auth.clone();
        headers.push(("Trackex-Operation-Id", "speed-1".to_owned()));
        let (status, reply) = send(&router, "POST", "/v1/ingest/overland", &headers, body.to_owned()).await;
        assert_eq!(status, StatusCode::OK, "{reply}");
        drop(router);
        let mut conn = Connection::open(&f.database).unwrap();
        let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
        let (head, journal) = witness.proof(&mut conn).unwrap();
        let staged =
            replay::stage_witnessed(&package, &head, &journal, &f.recovery.deltas, &f.out, "speed");
        assert!(staged.is_ok(), "{staged:?}");
    });
}
