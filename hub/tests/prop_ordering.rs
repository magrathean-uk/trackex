//! Property tests for equal-time ordering and Watch privacy-gap markers (W12): the same accepted
//! batches give the same history whatever order they arrive in and however often a batch is
//! replayed, and every cached view read between deliveries is invalidated so that it matches a
//! cold build of the final history. The derived break is also checked against the documented
//! rule: an explicit break, or the earliest later Watch point of the marker's own install.
//!
//! Synthetic, fictional coordinates only. `PROPTEST_CASES` raises the case count; this test runs
//! `PROPTEST_CASES / 10` (at least the default) because each case builds two hubs.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use hub::api::ApiState;
use hub::api::ingest::{WATCH_GAPS_PATH, parse_timestamp};
use hub::auth::token;
use hub::geo::day::{build_levels, next_cold, write_built};
use hub::store::{Store, geometry, invitations};
use proptest::prelude::*;
use rusqlite::Connection;
use serde_json::{Map, Value, json};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;
const DEFAULT_CASES: u32 = 24;
const DAYS: [&str; 2] = ["2026-06-14", "2026-06-15"];
/// Twelve one-second slots straddling UTC midnight, so a successor can fall on the next day.
const SLOTS: i64 = 12;
/// The first slot of the second day: [`BASE`] is six seconds before midnight.
const MIDNIGHT_SLOT: i64 = 6;
const BASE: &str = "2026-06-14T23:59:54Z";

fn config() -> ProptestConfig {
    ProptestConfig {
        cases: match std::env::var("PROPTEST_CASES")
            .ok()
            .and_then(|v| v.parse::<u32>().ok())
        {
            Some(n) => (n / 10).max(DEFAULT_CASES),
            None => DEFAULT_CASES,
        },
        failure_persistence: None,
        // Each case builds two hubs: bound shrinking so a failure reports in minutes.
        max_shrink_iters: 512,
        ..ProptestConfig::default()
    }
}

/// (device_id, source) streams. Two Watch installs and a phone share the same slots, so equal
/// milliseconds across installs and sources are common.
const STREAMS: &[(&str, &str)] = &[
    ("phone-1", "phone"),
    ("watch-a", "watch"),
    ("watch-b", "watch"),
    ("phone-1", "overland"),
];
const WATCH_STREAMS: &[usize] = &[1, 2];

fn base_ms() -> i64 {
    parse_timestamp(BASE).unwrap().0
}

fn slot_text(slot: i64) -> String {
    hub::auth::iso_utc_ms(base_ms() + slot * 1000)
}

#[derive(Clone, Debug)]
struct Occurrence {
    stream: usize,
    slot: i64,
    explicit_break: bool,
}

#[derive(Clone, Debug)]
struct Delivery {
    points: Vec<Occurrence>,
    /// (Watch stream, after ms).
    gaps: Vec<(usize, i64)>,
}

impl Delivery {
    /// A key's payload is a function of the key, so a replayed key carries the same point; only
    /// the explicit break flag differs between occurrences (it only ever rises).
    fn feature(o: &Occurrence) -> Value {
        let (device, source) = STREAMS[o.stream];
        let lat = 51.5 + o.stream as f64 * 0.001 + o.slot as f64 * 0.0001;
        let lon = -0.1 + o.slot as f64 * 0.0002 - o.stream as f64 * 0.0005;
        let mut p = Map::new();
        p.insert("timestamp".into(), json!(slot_text(o.slot)));
        p.insert("device_id".into(), json!(device));
        p.insert("trackex_source".into(), json!(source));
        p.insert("speed".into(), json!(1.5));
        p.insert(
            "trackex_keep".into(),
            json!((o.slot + o.stream as i64) % 5 == 0),
        );
        if o.explicit_break {
            p.insert("trackex_break".into(), json!(true));
        }
        json!({"type": "Feature", "geometry": {"type": "Point", "coordinates": [lon, lat]}, "properties": p})
    }

    fn request(&self) -> (&'static str, String) {
        let locations: Vec<Value> = self.points.iter().map(Self::feature).collect();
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

fn occurrence() -> impl Strategy<Value = Occurrence> {
    (0..STREAMS.len(), 0..SLOTS, prop::bool::weighted(0.2)).prop_map(
        |(stream, slot, explicit_break)| Occurrence {
            stream,
            slot,
            explicit_break,
        },
    )
}

/// A marker with its carrier: a later point of the same install in the same body, as the route
/// requires. Markers sit on a slot or half a second after it.
fn marker() -> impl Strategy<Value = ((usize, i64), Occurrence)> {
    (
        prop::sample::select(WATCH_STREAMS),
        0..SLOTS - 1,
        prop_oneof![Just(0i64), Just(500i64)],
        0..SLOTS,
        prop::bool::weighted(0.2),
    )
        .prop_map(|(stream, slot, sub, carrier, explicit_break)| {
            let carrier = (slot + 1 + carrier).min(SLOTS - 1);
            (
                (stream, base_ms() + slot * 1000 + sub),
                Occurrence {
                    stream,
                    slot: carrier,
                    explicit_break,
                },
            )
        })
}

fn delivery() -> impl Strategy<Value = Delivery> {
    (
        prop::collection::vec(occurrence(), 0..8),
        prop::collection::vec(marker(), 0..3),
    )
        .prop_filter_map("a body needs a point", |(mut points, markers)| {
            let mut gaps = Vec::new();
            for (gap, carrier) in markers {
                if !gaps.contains(&gap) {
                    gaps.push(gap);
                }
                points.push(carrier);
            }
            (!points.is_empty()).then_some(Delivery { points, gaps })
        })
}

/// Deliveries, an arrival order containing every delivery at least once with some replays, and a
/// second independent arrival order of the same multiset shape.
fn scenario() -> impl Strategy<Value = (Vec<Delivery>, Vec<usize>, Vec<usize>)> {
    prop::collection::vec(delivery(), 1..7).prop_flat_map(|deliveries| {
        let n = deliveries.len();
        let order = |extra: prop::collection::SizeRange| {
            prop::collection::vec(0..n, extra).prop_flat_map(move |replays| {
                let mut all: Vec<usize> = (0..n).collect();
                all.extend(replays);
                Just(all).prop_shuffle()
            })
        };
        (Just(deliveries), order((0..4).into()), order((0..1).into()))
    })
}

// ---- running a hub ----

struct TempHub {
    dir: PathBuf,
    db: PathBuf,
    app: axum::Router,
    bearer: String,
}

impl Drop for TempHub {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

async fn call(
    app: &axum::Router,
    method: &str,
    path: &str,
    bearer: &str,
    body: String,
) -> (StatusCode, Option<String>, Vec<u8>) {
    let request = Request::builder()
        .method(method)
        .uri(path)
        .header("Authorization", format!("Bearer {bearer}"))
        .body(Body::from(body))
        .unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let cache = response
        .headers()
        .get(header::CACHE_CONTROL)
        .map(|v| v.to_str().unwrap().to_owned());
    let bytes = axum::body::to_bytes(response.into_body(), 64 << 20)
        .await
        .unwrap();
    (status, cache, bytes.to_vec())
}

async fn start() -> TempHub {
    let dir = std::env::temp_dir().join(format!("trackex-prop-order-{}", token::new_uuid()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("hub.sqlite");
    drop(Store::open(&db).unwrap());
    let code = token::new_secret();
    invitations::insert_invitation(
        &Connection::open(&db).unwrap(),
        &token::sha256(code.as_bytes()),
        NOW,
        NOW + 3_600_000,
    )
    .unwrap();
    let app = hub::api::router(ApiState::with_clock(db.clone(), Arc::new(|| NOW)));
    let body = json!({"code": code, "device_name": "prop"}).to_string();
    let (status, _, reply) = call(&app, "POST", "/v1/pair", "", body).await;
    assert_eq!(status, StatusCode::OK);
    let reply: Value = serde_json::from_slice(&reply).unwrap();
    let bearer = reply["token"].as_str().unwrap().to_owned();
    TempHub {
        dir,
        db,
        app,
        bearer,
    }
}

/// Slippy tile containing the fictional points, at zoom `z`.
fn tile_of(z: u32) -> (u32, u32) {
    let (lat, lon) = (51.5f64, -0.1f64);
    let n = f64::from(1u32 << z);
    let x = ((lon + 180.0) / 360.0 * n).floor() as u32;
    let y =
        ((1.0 - lat.to_radians().tan().asinh() / std::f64::consts::PI) / 2.0 * n).floor() as u32;
    (x, y)
}

/// Every cached read the clients use; reading them between deliveries fills the caches.
fn reads() -> Vec<String> {
    let mut paths = vec![format!("/v1/days?from={}&to={}", DAYS[0], DAYS[1])];
    for d in DAYS {
        paths.push(format!("/v1/days/{d}"));
    }
    for level in 0..=3 {
        paths.push(format!("/v1/tracks?period=all&level={level}"));
        paths.push(format!(
            "/v1/tracks?period=day&at={}&level={level}",
            DAYS[1]
        ));
    }
    for z in [8, 14] {
        let (x, y) = tile_of(z);
        paths.push(format!("/v1/tiles/{z}/{x}/{y}?v=2"));
    }
    paths
}

type PointRow = (String, i64, String, String, String, bool, bool, String);

#[derive(Debug, PartialEq)]
struct Outcome {
    rows: Vec<PointRow>,
    gaps: Vec<(String, i64)>,
    /// (device, ts, source, effective break) per day in reply order.
    effective: Vec<Vec<(String, i64, String, bool)>>,
    /// Final reply bodies of [`reads`].
    bodies: Vec<(String, Vec<u8>)>,
}

/// (status, `Cache-Control`, body).
type Reply = (StatusCode, Option<String>, Vec<u8>);

/// A successful reply drawn from only the warm days, which the next one may complete.
fn is_partial((status, cache, _): &Reply) -> bool {
    *status == StatusCode::OK && cache.as_deref() == Some("no-store")
}

/// The body of a reply that can be compared: successful and complete.
fn final_body(path: &str, reply: Reply) -> Vec<u8> {
    assert!(!is_partial(&reply), "{path}: still partial after warm-up");
    let (status, _, body) = reply;
    assert_eq!(
        status,
        StatusCode::OK,
        "{path}: {}",
        String::from_utf8_lossy(&body)
    );
    body
}

/// Builds the geometry of every cold day, with the steps the background warmer takes.
fn warm(db: &Path) {
    let conn = Connection::open(db).unwrap();
    let mut before: Option<String> = None;
    while let Some(next) = next_cold(&conn, None, before.as_deref()).unwrap() {
        let read = next.read.expect("a cold day can be read");
        assert!(write_built(&conn, &build_levels(read)).unwrap());
        before = Some(next.day);
    }
}

async fn get(hub: &TempHub, path: &str) -> Reply {
    call(&hub.app, "GET", path, &hub.bearer, String::new()).await
}

/// The complete body of `path`, warming the cold days when the first reply is partial.
async fn read_final(hub: &TempHub, path: &str) -> Vec<u8> {
    let mut reply = get(hub, path).await;
    if is_partial(&reply) {
        warm(&hub.db);
        reply = get(hub, path).await;
    }
    final_body(path, reply)
}

async fn read_all(hub: &TempHub) -> Vec<(String, Vec<u8>)> {
    let mut out = Vec::new();
    for path in reads() {
        let body = read_final(hub, &path).await;
        out.push((path, body));
    }
    out
}

/// The effective breaks of each day, in reply order.
fn effective_breaks(conn: &Connection) -> Vec<Vec<(String, i64, String, bool)>> {
    DAYS.iter()
        .map(|d| {
            geometry::day_points(conn, d)
                .unwrap()
                .into_iter()
                .map(|p| {
                    (
                        p.device_id,
                        p.ts_ms,
                        p.source.as_str().to_owned(),
                        p.break_before,
                    )
                })
                .collect()
        })
        .collect()
}

fn stored_gaps(conn: &Connection) -> Vec<(String, i64)> {
    conn.prepare("SELECT device_id, t_ms FROM watch_privacy_gap ORDER BY device_id, t_ms")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}

/// The markers the deliveries carry, one of each, by device and time.
fn expected_gaps(deliveries: &[Delivery]) -> Vec<(String, i64)> {
    deliveries
        .iter()
        .flat_map(|d| &d.gaps)
        .map(|&(stream, after)| (STREAMS[stream].0.to_owned(), after))
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

async fn run(deliveries: &[Delivery], order: &[usize], read_between: bool) -> Outcome {
    let hub = start().await;
    for &i in order {
        let (path, body) = deliveries[i].request();
        let (status, _, reply) = call(&hub.app, "POST", path, &hub.bearer, body).await;
        assert_eq!(
            status,
            StatusCode::OK,
            "{}",
            String::from_utf8_lossy(&reply)
        );
        if read_between {
            read_all(&hub).await;
        }
    }
    let bodies = read_all(&hub).await;
    let conn = Connection::open(&hub.db).unwrap();
    let rows = conn
        .prepare(
            "SELECT device_id, ts_ms, source, CAST(lat AS TEXT), CAST(lon AS TEXT), break_before,
                    keep, day FROM points ORDER BY device_id, ts_ms, source",
        )
        .unwrap()
        .query_map([], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
                r.get(6)?,
                r.get(7)?,
            ))
        })
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let gaps = stored_gaps(&conn);
    let effective = effective_breaks(&conn);
    Outcome {
        rows,
        gaps,
        effective,
        bodies,
    }
}

/// The documented rule, computed from the deliveries alone: every key once, its explicit break
/// the OR of its occurrences, and a marker breaking only the earliest later point of its install.
fn expected_effective(deliveries: &[Delivery]) -> Vec<Vec<(String, i64, String, bool)>> {
    let mut explicit: BTreeMap<(usize, i64), bool> = BTreeMap::new();
    let mut gaps = BTreeSet::new();
    for d in deliveries {
        for o in &d.points {
            *explicit.entry((o.stream, o.slot)).or_default() |= o.explicit_break;
        }
        gaps.extend(d.gaps.iter().copied());
    }
    let ts = |slot: i64| base_ms() + slot * 1000;
    let mut derived = BTreeSet::new();
    for &(stream, after) in &gaps {
        if let Some(&(s, slot)) = explicit
            .keys()
            .filter(|&&(s, slot)| s == stream && ts(slot) > after)
            .min_by_key(|&&(_, slot)| slot)
        {
            derived.insert((s, slot));
        }
    }
    let priority = |source: &str| match source {
        "phone" => 0,
        "watch" => 1,
        _ => 4,
    };
    let mut rows: Vec<_> = explicit
        .iter()
        .map(|(&(stream, slot), &brk)| {
            let (device, source) = STREAMS[stream];
            (
                ts(slot),
                priority(source),
                device.to_owned(),
                source.to_owned(),
                brk || derived.contains(&(stream, slot)),
            )
        })
        .collect();
    rows.sort();
    let midnight = ts(MIDNIGHT_SLOT);
    [false, true]
        .into_iter()
        .map(|second_day| {
            rows.iter()
                .filter(|r| (r.0 >= midnight) == second_day)
                .map(|r| (r.2.clone(), r.0, r.3.clone(), r.4))
                .collect()
        })
        .collect()
}

proptest! {
    #![proptest_config(config())]

    #[test]
    fn arrival_order_and_replay_do_not_change_history((deliveries, first, second) in scenario()) {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let warm = runtime.block_on(run(&deliveries, &first, true));
        let cold = runtime.block_on(run(&deliveries, &second, false));
        prop_assert_eq!(&warm.effective, &expected_effective(&deliveries));
        prop_assert_eq!(&warm.gaps, &expected_gaps(&deliveries));
        prop_assert_eq!(&warm.rows, &cold.rows);
        prop_assert_eq!(&warm.gaps, &cold.gaps);
        prop_assert_eq!(&warm.effective, &cold.effective);
        prop_assert_eq!(warm.bodies.len(), cold.bodies.len());
        for ((path, wb), (_, cb)) in warm.bodies.iter().zip(&cold.bodies) {
            prop_assert!(
                wb == cb,
                "{} differs after reordering:\nwarm {}\ncold {}",
                path,
                String::from_utf8_lossy(wb),
                String::from_utf8_lossy(cb)
            );
        }
    }
}

#[test]
#[should_panic(expected = "500")]
fn a_failed_read_is_not_comparable() {
    final_body(
        "/v1/days",
        (StatusCode::INTERNAL_SERVER_ERROR, None, Vec::new()),
    );
}

#[test]
#[should_panic(expected = "still partial")]
fn a_partial_read_is_not_comparable() {
    let partial = (StatusCode::OK, Some("no-store".to_owned()), Vec::new());
    final_body("/v1/tiles", partial);
}

/// A tile of a cold day is partial; [`read_final`] warms the day and returns only the whole tile.
#[tokio::test]
async fn reading_completes_a_partial_tile() {
    let hub = start().await;
    let delivery = Delivery {
        points: vec![Occurrence {
            stream: 0,
            slot: 0,
            explicit_break: false,
        }],
        gaps: Vec::new(),
    };
    let (path, body) = delivery.request();
    let (status, _, _) = call(&hub.app, "POST", path, &hub.bearer, body).await;
    assert_eq!(status, StatusCode::OK);
    let (x, y) = tile_of(8);
    let tile = format!("/v1/tiles/8/{x}/{y}?v=2");
    // Nothing has built the day yet, and a partial read builds nothing.
    let cold = get(&hub, &tile).await;
    assert!(is_partial(&cold), "{:?}", cold.1);
    let whole = read_final(&hub, &tile).await;
    assert_eq!(final_body(&tile, get(&hub, &tile).await), whole);
}

/// A marker shifted by one millisecond would pass over a point that arrives late, 1 ms after it.
#[tokio::test]
async fn a_late_point_one_millisecond_after_a_marker_takes_its_break() {
    let hub = start().await;
    let after = base_ms() + 5_500;
    let watch = |ts: i64| {
        json!({"type": "Feature", "geometry": {"type": "Point", "coordinates": [-0.1, 51.5]},
            "properties": {"timestamp": hub::auth::iso_utc_ms(ts), "device_id": "watch-a",
                "trackex_source": "watch"}})
    };
    let row = |ts: i64, broken: bool| ("watch-a".to_owned(), ts, "watch".to_owned(), broken);
    // The marker is half a second before midnight and its first successor on the next day.
    let successor = base_ms() + 7_000;
    let body = json!({
        "locations": [watch(successor)],
        "watch_privacy_gaps": [{"device_id": "watch-a", "after_ms": after}]
    });
    let (status, _, _) = call(
        &hub.app,
        "POST",
        WATCH_GAPS_PATH,
        &hub.bearer,
        body.to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    read_all(&hub).await;
    let conn = Connection::open(&hub.db).unwrap();
    assert_eq!(stored_gaps(&conn), [("watch-a".to_owned(), after)]);
    assert_eq!(
        effective_breaks(&conn),
        [vec![], vec![row(successor, true)]]
    );

    let late = json!({"locations": [watch(after + 1)]});
    let (status, _, _) = call(
        &hub.app,
        "POST",
        "/v1/ingest/overland",
        &hub.bearer,
        late.to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    read_all(&hub).await;
    assert_eq!(stored_gaps(&conn), [("watch-a".to_owned(), after)]);
    assert_eq!(
        effective_breaks(&conn),
        [vec![row(after + 1, true)], vec![row(successor, false)]]
    );
}
