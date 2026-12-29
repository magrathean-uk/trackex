//! Property tests for the untrusted ingest wire: arbitrary bytes and arbitrary JSON never panic
//! a decoder and are refused with the agreed 400 codes; generated valid batches decode point for
//! point; one corrupted field refuses the whole batch; the Watch privacy-gap route accepts only
//! markers carried by a later point of the same install.
//!
//! `PROPTEST_CASES` raises every case count (default modest so `cargo test` stays quick).

use std::path::PathBuf;
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::ApiState;
use hub::api::delete::parse_circle;
use hub::api::delete_keys::parse_keys;
use hub::api::ingest::{MAX_FEATURES, WATCH_GAPS_PATH, parse_batch, parse_timestamp};
use hub::auth::{iso_utc_ms, token};
use hub::store::{Store, invitations};
use proptest::prelude::*;
use proptest::test_runner::TestRunner;
use serde_json::{Map, Value, json};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;

fn config(default_cases: u32) -> ProptestConfig {
    let mut c = ProptestConfig::default();
    if std::env::var_os("PROPTEST_CASES").is_none() {
        c.cases = default_cases;
    }
    c.failure_persistence = None;
    c
}

// ---- strategies ----

const KEYS: &[&str] = &[
    "locations",
    "type",
    "geometry",
    "properties",
    "coordinates",
    "timestamp",
    "speed",
    "horizontal_accuracy",
    "altitude",
    "course",
    "device_id",
    "trackex_source",
    "trackex_event",
    "trackex_synthetic",
    "trackex_break",
    "trackex_keep",
    "trackex_import_run",
    "watch_privacy_gaps",
    "after_ms",
    "lat",
    "lon",
    "radius_m",
    "source",
    "run",
    "ts_ms",
];

const WORDS: &[&str] = &[
    "Feature",
    "Point",
    "LineString",
    "watch",
    "phone",
    "overland",
    "health",
    "gpx",
    "timeline",
    "arrived",
    "left",
    "watch-a",
    "run-1",
    "2026-06-14T11:00:00Z",
    "2026-06-14T11:00:00.5+01:00",
    "2026-02-30T11:00:00Z",
    "0000-01-01T00:00:00-14:00",
    "9999-12-31T23:59:59.999+1400",
    "",
];

fn json_value() -> impl Strategy<Value = Value> {
    let leaf = prop_oneof![
        Just(Value::Null),
        any::<bool>().prop_map(Value::Bool),
        any::<i64>().prop_map(Value::from),
        any::<f64>()
            .prop_map(|f| serde_json::Number::from_f64(f).map_or(Value::Null, Value::Number)),
        (-200.0f64..200.0).prop_map(Value::from),
        prop::sample::select(WORDS).prop_map(Value::from),
        ".{0,12}".prop_map(Value::from),
    ];
    leaf.prop_recursive(5, 96, 8, |inner| {
        prop_oneof![
            prop::collection::vec(inner.clone(), 0..6).prop_map(Value::Array),
            prop::collection::vec((prop::sample::select(KEYS), inner), 0..8).prop_map(|kv| {
                Value::Object(kv.into_iter().map(|(k, v)| (k.to_owned(), v)).collect())
            }),
        ]
    })
}

/// Bytes that mostly look like JSON: a generated value, sometimes truncated or with one byte
/// replaced, so the decoders see deep and nearly valid input as well as noise.
fn jsonish_bytes() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        prop::collection::vec(any::<u8>(), 0..256),
        json_value().prop_map(|v| v.to_string().into_bytes()),
        (json_value(), any::<prop::sample::Index>(), any::<u8>()).prop_map(|(v, at, b)| {
            let mut s = v.to_string().into_bytes();
            if !s.is_empty() {
                let i = at.index(s.len());
                s[i] = b;
            }
            s
        }),
        (valid_batch(Some("watch")), any::<prop::sample::Index>()).prop_map(|(b, at)| {
            let s = b.to_string().into_bytes();
            let cut = at.index(s.len());
            s[..cut].to_vec()
        }),
    ]
}

#[derive(Clone, Debug)]
struct Stamp {
    year: i64,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
    fraction: Option<String>,
    offset_min: i32,
    offset_style: u8,
    lower: bool,
}

fn days_in(year: i64, month: u32) -> u32 {
    match month {
        2 if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn stamp() -> impl Strategy<Value = Stamp> {
    (
        (0i64..=9999, 1u32..=12, 1u32..=31),
        (0u32..24, 0u32..60, 0u32..60),
        prop::option::of("[0-9]{1,9}"),
        -840i32..=840,
        0u8..3,
        any::<bool>(),
    )
        .prop_map(
            |((year, month, day), (hour, minute, second), fraction, offset_min, style, lower)| {
                Stamp {
                    year,
                    month,
                    day: day.min(days_in(year, month)),
                    hour,
                    minute,
                    second,
                    fraction,
                    // `+hh` cannot carry minutes.
                    offset_min: if style == 2 {
                        offset_min / 60 * 60
                    } else {
                        offset_min
                    },
                    offset_style: style,
                    lower,
                }
            },
        )
}

impl Stamp {
    /// Whether ingest takes the date: year 1 or later on the local and on the UTC calendar.
    fn is_since_year_one(&self) -> bool {
        self.year >= 1
            && parse_timestamp(&self.text()).is_ok_and(|(ms, _)| iso_utc_ms(ms).as_str() >= "0001")
    }

    fn text(&self) -> String {
        let (t, z) = if self.lower { ('t', 'z') } else { ('T', 'Z') };
        let mut s = format!(
            "{:04}-{:02}-{:02}{t}{:02}:{:02}:{:02}",
            self.year, self.month, self.day, self.hour, self.minute, self.second
        );
        if let Some(f) = &self.fraction {
            s.push('.');
            s.push_str(f);
        }
        if self.offset_min == 0 && self.offset_style == 0 {
            s.push(z);
        } else {
            let sign = if self.offset_min < 0 { '-' } else { '+' };
            let (h, m) = (self.offset_min.abs() / 60, self.offset_min.abs() % 60);
            match self.offset_style {
                0 => s.push_str(&format!("{sign}{h:02}:{m:02}")),
                1 => s.push_str(&format!("{sign}{h:02}{m:02}")),
                _ => s.push_str(&format!("{sign}{h:02}")),
            }
        }
        s
    }

    fn millis(&self) -> i64 {
        self.fraction.as_ref().map_or(0, |f| {
            let mut d: String = f.chars().take(3).collect();
            while d.len() < 3 {
                d.push('0');
            }
            d.parse().unwrap()
        })
    }
}

fn feature(lon: f64, lat: f64, ts: &str, props: Map<String, Value>) -> Value {
    let mut p = props;
    p.insert("timestamp".into(), Value::from(ts));
    json!({"type": "Feature", "geometry": {"type": "Point", "coordinates": [lon, lat]}, "properties": p})
}

fn optional_props() -> impl Strategy<Value = Map<String, Value>> {
    (
        prop::option::of(-5.0f64..80.0),
        prop::option::of(-5.0f64..500.0),
        prop::option::of(-400.0f64..9000.0),
        prop::option::of(-1.0f64..359.9),
        prop::option::of(prop::sample::select(&["arrived", "left"][..])),
        prop::option::of(any::<bool>()),
        prop::option::of(any::<bool>()),
        prop::option::of(any::<bool>()),
    )
        .prop_map(|(speed, acc, alt, course, event, synth, brk, keep)| {
            let mut m = Map::new();
            let mut put = |k: &str, v: Option<Value>| {
                if let Some(v) = v {
                    m.insert(k.into(), v);
                }
            };
            put("speed", speed.map(Value::from));
            put("horizontal_accuracy", acc.map(Value::from));
            put("altitude", alt.map(Value::from));
            put("course", course.map(Value::from));
            put("trackex_event", event.map(Value::from));
            put("trackex_synthetic", synth.map(Value::from));
            put("trackex_break", brk.map(Value::from));
            put("trackex_keep", keep.map(Value::from));
            m
        })
}

/// A valid Overland batch of 1 to 20 features; `source` pins `trackex_source` when given.
fn valid_batch(source: Option<&'static str>) -> impl Strategy<Value = Value> {
    let one = (
        -180.0f64..=180.0,
        -90.0f64..=90.0,
        stamp().prop_filter("dated in year 1 or later", Stamp::is_since_year_one),
        optional_props(),
        "[a-z0-9-]{1,20}",
        prop::sample::select(&["phone", "watch", "overland", "gpx", "health", "timeline"][..]),
    )
        .prop_map(move |(lon, lat, ts, mut props, device, src)| {
            props.insert("device_id".into(), Value::from(device));
            let src = source.unwrap_or(src);
            props.insert("trackex_source".into(), Value::from(src));
            if matches!(src, "gpx" | "health" | "timeline") {
                props.insert("trackex_import_run".into(), Value::from("run-1"));
            }
            feature(lon, lat, &ts.text(), props)
        });
    prop::collection::vec(one, 1..20).prop_map(|f| json!({ "locations": f }))
}

#[derive(Clone, Debug)]
enum Corruption {
    Lon(f64),
    Lat(f64),
    CoordCount(usize),
    FeatureType(String),
    GeometryType(String),
    GeometryExtra,
    Timestamp(String),
    Course(f64),
    Source(String),
    Event(String),
    LongDevice(usize),
    NullMember(&'static str),
    WrongType(&'static str),
    ImportRun(String),
    DuplicateMember,
    EmptyLocations,
    MissingLocations,
    GapsOnOverland,
}

fn corruption() -> impl Strategy<Value = Corruption> {
    let bad_lon = prop_oneof![180.000_001f64..1e9, -1e9f64..-180.000_001];
    let bad_lat = prop_oneof![90.000_001f64..1e9, -1e9f64..-90.000_001];
    prop_oneof![
        bad_lon.prop_map(Corruption::Lon),
        bad_lat.prop_map(Corruption::Lat),
        prop::sample::select(&[0usize, 1, 4, 7][..]).prop_map(Corruption::CoordCount),
        "[A-Za-z]{0,10}"
            .prop_filter("not Feature", |s| s != "Feature")
            .prop_map(Corruption::FeatureType),
        "[A-Za-z]{0,10}"
            .prop_filter("not Point", |s| s != "Point")
            .prop_map(Corruption::GeometryType),
        Just(Corruption::GeometryExtra),
        prop_oneof![
            Just("2026-06-14T11:00:00".to_owned()),
            Just("2026-13-01T00:00:00Z".to_owned()),
            Just("2026-02-29T00:00:00Z".to_owned()),
            Just("2026-06-14T24:00:00Z".to_owned()),
            Just("2026-06-14T11:60:00Z".to_owned()),
            Just("2026-06-14T11:00:60Z".to_owned()),
            Just("2026-06-14T11:00:00+14:01".to_owned()),
            Just("2026-06-14T11:00:00+01:60".to_owned()),
            Just("2026-06-14T11:00:00.Z".to_owned()),
            Just("2026-06-14 11:00:00Z".to_owned()),
            Just("２０２６-06-14T11:00:00Z".to_owned()),
            ".{0,24}".prop_filter("not a timestamp", |s| parse_timestamp(s).is_err()),
        ]
        .prop_map(Corruption::Timestamp),
        (360.0f64..1e9).prop_map(Corruption::Course),
        "[a-z]{0,10}"
            .prop_filter("unknown", |s| !matches!(
                s.as_str(),
                "overland" | "phone" | "watch" | "health" | "gpx" | "timeline"
            ))
            .prop_map(Corruption::Source),
        "[a-z]{0,10}"
            .prop_filter("unknown", |s| !matches!(s.as_str(), "arrived" | "left"))
            .prop_map(Corruption::Event),
        (129usize..400).prop_map(Corruption::LongDevice),
        prop::sample::select(
            &[
                "speed",
                "horizontal_accuracy",
                "altitude",
                "course",
                "device_id",
                "trackex_source",
                "trackex_synthetic",
                "trackex_break",
                "trackex_keep",
                "trackex_import_run",
                "timestamp"
            ][..]
        )
        .prop_map(Corruption::NullMember),
        prop::sample::select(&["speed", "trackex_break", "device_id", "timestamp"][..])
            .prop_map(Corruption::WrongType),
        prop_oneof![
            Just(String::new()),
            "[a-z]{65,80}",
            "[a-z]{1,5}[ _./][a-z]{1,5}"
        ]
        .prop_map(Corruption::ImportRun),
        Just(Corruption::DuplicateMember),
        Just(Corruption::EmptyLocations),
        Just(Corruption::MissingLocations),
        Just(Corruption::GapsOnOverland),
    ]
}

/// Applies `c` to feature `at` of `batch`, returning the body bytes.
fn corrupt(mut batch: Value, at: prop::sample::Index, c: &Corruption) -> Vec<u8> {
    let n = batch["locations"].as_array().unwrap().len();
    let i = at.index(n);
    let f = &mut batch["locations"][i];
    match c {
        Corruption::Lon(v) => f["geometry"]["coordinates"][0] = json!(v),
        Corruption::Lat(v) => f["geometry"]["coordinates"][1] = json!(v),
        Corruption::CoordCount(k) => {
            f["geometry"]["coordinates"] = Value::Array((0..*k).map(|_| json!(1.0)).collect());
        }
        Corruption::FeatureType(s) => f["type"] = json!(s),
        Corruption::GeometryType(s) => f["geometry"]["type"] = json!(s),
        Corruption::GeometryExtra => f["geometry"]["bbox"] = json!([0, 0, 1, 1]),
        Corruption::Timestamp(s) => f["properties"]["timestamp"] = json!(s),
        Corruption::Course(v) => f["properties"]["course"] = json!(v),
        Corruption::Source(s) => f["properties"]["trackex_source"] = json!(s),
        Corruption::Event(s) => f["properties"]["trackex_event"] = json!(s),
        Corruption::LongDevice(k) => f["properties"]["device_id"] = json!("d".repeat(*k)),
        Corruption::NullMember(k) => f["properties"][*k] = Value::Null,
        Corruption::WrongType(k) => {
            f["properties"][*k] = match *k {
                "speed" => json!("fast"),
                "trackex_break" => json!(1),
                _ => json!(12),
            };
        }
        Corruption::ImportRun(s) => f["properties"]["trackex_import_run"] = json!(s),
        Corruption::DuplicateMember => {
            // serde_json maps cannot hold a duplicate, so splice one into the text.
            let text = batch.to_string();
            return text
                .replacen(
                    "\"properties\":{",
                    "\"properties\":{\"speed\":1,\"speed\":2,",
                    1,
                )
                .into_bytes();
        }
        Corruption::EmptyLocations => batch["locations"] = json!([]),
        Corruption::MissingLocations => batch = json!({ "points": batch["locations"].clone() }),
        Corruption::GapsOnOverland => {
            batch["watch_privacy_gaps"] = json!([{"device_id": "watch-a", "after_ms": 0}]);
        }
    }
    batch.to_string().into_bytes()
}

fn within_one_ulp(a: f64, b: f64) -> bool {
    a == b || a.to_bits().abs_diff(b.to_bits()) == 1
}

fn assert_refused(r: Result<Vec<hub::store::points::NewPoint>, hub::api::ApiError>) {
    let e = r.expect_err("corrupted batch was accepted");
    assert_eq!(e.status, StatusCode::BAD_REQUEST);
    assert!(
        matches!(e.code, "invalid_body" | "too_many_features"),
        "{}",
        e.code
    );
}

// ---- pure decoder properties ----

proptest! {
    #![proptest_config(config(256))]

    #[test]
    fn parse_batch_never_panics_and_refuses_with_agreed_codes(bytes in jsonish_bytes()) {
        if let Err(e) = parse_batch(&bytes) {
            prop_assert_eq!(e.status, StatusCode::BAD_REQUEST);
            prop_assert!(matches!(e.code, "invalid_body" | "too_many_features"), "{}", e.code);
        }
    }

    #[test]
    fn other_body_decoders_never_panic(bytes in jsonish_bytes()) {
        if let Err(e) = parse_circle(&bytes) {
            prop_assert_eq!(e.status, StatusCode::BAD_REQUEST);
        }
        if let Err(e) = parse_keys(&bytes) {
            prop_assert!(e.status.is_client_error(), "{}", e.status);
        }
        if let Ok(s) = std::str::from_utf8(&bytes) {
            let _ = parse_timestamp(s);
        }
    }

    #[test]
    fn parse_timestamp_never_panics_on_text(s in ".{0,40}") {
        let _ = parse_timestamp(&s);
    }

    #[test]
    fn valid_timestamps_round_trip(st in stamp()) {
        let text = st.text();
        let (utc_ms, off) = parse_timestamp(&text).map_err(TestCaseError::fail)?;
        prop_assert_eq!(off, st.offset_min, "{}", text);
        prop_assert_eq!(utc_ms.rem_euclid(1000), st.millis(), "{}", text);
        // The local wall clock reconstructed by the independent formatter is the one sent.
        let local = iso_utc_ms(utc_ms + i64::from(off) * 60_000);
        let sent = format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}",
            st.year, st.month, st.day, st.hour, st.minute, st.second
        );
        prop_assert_eq!(&local[..19], sent.as_str(), "{}", text);
    }

    #[test]
    fn valid_batches_decode_point_for_point(batch in valid_batch(None)) {
        let bytes = batch.to_string().into_bytes();
        let points = parse_batch(&bytes).map_err(|e| TestCaseError::fail(e.message))?;
        let features = batch["locations"].as_array().unwrap();
        prop_assert_eq!(points.len(), features.len());
        for (p, f) in points.iter().zip(features) {
            let c = &f["geometry"]["coordinates"];
            // Within one ULP, not exact: see `coordinates_decode_exactly` (HUB-FUZZ-1).
            prop_assert!(within_one_ulp(p.lon, c[0].as_f64().unwrap()), "{} {}", p.lon, c[0]);
            prop_assert!(within_one_ulp(p.lat, c[1].as_f64().unwrap()), "{} {}", p.lat, c[1]);
            let ts = f["properties"]["timestamp"].as_str().unwrap();
            prop_assert_eq!(Ok((p.ts_ms, p.utc_offset_min)), parse_timestamp(ts));
            prop_assert_eq!(
                p.break_before,
                f["properties"]["trackex_break"].as_bool().unwrap_or(false)
            );
            if p.source.is_import() {
                prop_assert_eq!(p.device_id.as_str(), "import");
            } else {
                prop_assert_eq!(Some(p.device_id.as_str()), f["properties"]["device_id"].as_str());
            }
        }
    }

    #[test]
    fn one_corrupted_field_refuses_the_whole_batch(
        batch in valid_batch(None),
        at in any::<prop::sample::Index>(),
        c in corruption(),
    ) {
        assert_refused(parse_batch(&corrupt(batch, at, &c)));
    }
}

proptest! {
    #![proptest_config(config(4))]

    #[test]
    fn more_than_max_features_is_too_many_features(extra in 1usize..40) {
        let f = feature(1.0, 2.0, "2026-06-14T11:00:00Z", Map::new());
        let body = json!({ "locations": vec![f; MAX_FEATURES + extra] }).to_string();
        let e = parse_batch(body.as_bytes()).unwrap_err();
        prop_assert_eq!(e.code, "too_many_features");
    }
}

// ---- route properties (the Watch privacy-gap decoder is private to the route) ----

/// A directory removed, with all in it, when dropped.
struct Directory(PathBuf);

impl Drop for Directory {
    fn drop(&mut self) {
        let removed = std::fs::remove_dir_all(&self.0);
        if !std::thread::panicking() {
            removed.unwrap();
        }
    }
}

/// Fields drop in this order: the hub closes its database before the directory goes.
struct Fixture {
    app: axum::Router,
    runtime: tokio::runtime::Runtime,
    bearer: String,
    dir: Directory,
}

impl Fixture {
    fn new() -> Self {
        let dir = Directory(std::env::temp_dir().join(format!(
            "trackex-prop-decode-{}-{}",
            std::process::id(),
            token::new_uuid()
        )));
        std::fs::create_dir_all(&dir.0).unwrap();
        let db = dir.0.join("hub.sqlite");
        let conn = Store::open(&db).unwrap();
        let code = token::new_secret();
        invitations::insert_invitation(
            conn.conn(),
            &token::sha256(code.as_bytes()),
            NOW,
            NOW + 3_600_000,
        )
        .unwrap();
        drop(conn);
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let app = hub::api::router(ApiState::with_clock(db, Arc::new(|| NOW)));
        let body = json!({"code": code, "device_name": "prop"}).to_string();
        let (status, reply) = runtime.block_on(send(&app, "/v1/pair", None, body.into_bytes()));
        assert_eq!(status, StatusCode::OK, "{reply}");
        let bearer = reply["token"].as_str().unwrap().to_owned();
        Self {
            app,
            runtime,
            bearer,
            dir,
        }
    }

    fn post(&self, path: &str, body: Vec<u8>) -> (StatusCode, Value) {
        self.runtime
            .block_on(send(&self.app, path, Some(&self.bearer), body))
    }
}

/// Runs one property on a fixture of its own, which is gone, directory and all, before a failure
/// is reported. Returns where the directory was and the outcome.
fn try_route_property<S: Strategy>(
    cases: u32,
    strategy: S,
    property: impl Fn(&Fixture, S::Value) -> Result<(), TestCaseError>,
) -> (PathBuf, Result<(), String>) {
    let fixture = Fixture::new();
    let dir = fixture.dir.0.clone();
    let outcome = TestRunner::new(config(cases))
        .run(&strategy, |value| property(&fixture, value))
        .map_err(|e| e.to_string());
    drop(fixture);
    (dir, outcome)
}

fn route_property<S: Strategy>(
    strategy: S,
    property: impl Fn(&Fixture, S::Value) -> Result<(), TestCaseError>,
) {
    let (_, outcome) = try_route_property(64, strategy, property);
    if let Err(e) = outcome {
        panic!("{e}");
    }
}

#[test]
fn route_fixtures_leave_no_directory_behind() {
    for fails in [false, true] {
        let (dir, outcome) = try_route_property(1, Just(()), |fixture, ()| {
            assert!(fixture.dir.0.join("hub.sqlite").is_file());
            prop_assert!(!fails);
            Ok(())
        });
        assert_eq!(outcome.is_err(), fails);
        assert!(!dir.exists(), "{}", dir.display());
    }
}

async fn send(
    app: &axum::Router,
    path: &str,
    bearer: Option<&str>,
    body: Vec<u8>,
) -> (StatusCode, Value) {
    let mut request = Request::builder().method("POST").uri(path);
    if let Some(b) = bearer {
        request = request.header("Authorization", format!("Bearer {b}"));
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
    let value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, value)
}

fn assert_route_outcome(status: StatusCode, reply: &Value) -> Result<(), TestCaseError> {
    if status == StatusCode::OK {
        prop_assert_eq!(&reply["result"], "ok");
    } else {
        prop_assert_eq!(status, StatusCode::BAD_REQUEST, "{}", reply);
        let code = reply["error"]["code"].as_str().unwrap_or("");
        prop_assert!(
            matches!(code, "invalid_body" | "too_many_features"),
            "{}",
            reply
        );
    }
    Ok(())
}

#[derive(Clone, Debug)]
struct GapCase {
    /// (install, second) Watch points carried in the body.
    points: Vec<(usize, i64)>,
    /// (install, after second, after sub-second ms) markers.
    gaps: Vec<(usize, i64, i64)>,
}

const INSTALLS: &[&str] = &["watch-a", "watch-b", "watch-c"];
const BASE: &str = "2026-06-14T11:00:";

fn gap_case() -> impl Strategy<Value = GapCase> {
    (
        prop::collection::vec((0..INSTALLS.len(), 0i64..20), 1..12),
        prop::collection::vec(
            (
                0..INSTALLS.len(),
                0i64..20,
                prop_oneof![Just(0i64), 1i64..1000],
            ),
            0..6,
        ),
    )
        .prop_map(|(points, gaps)| GapCase { points, gaps })
}

impl GapCase {
    fn base_ms() -> i64 {
        parse_timestamp(&format!("{BASE}00Z")).unwrap().0
    }

    /// What the route must decide, from the documented rule alone.
    fn acceptable(&self) -> bool {
        let base = Self::base_ms();
        let mut seen = std::collections::HashSet::new();
        !self.gaps.is_empty()
            && self.gaps.iter().all(|&(i, s, sub)| {
                let after = base + s * 1000 + sub;
                seen.insert((i, after))
                    && self
                        .points
                        .iter()
                        .any(|&(pi, ps)| pi == i && base + ps * 1000 > after)
            })
    }

    /// The body, naming install `i` as `point_device(i)` on its points and `gap_device(i)` on its
    /// markers.
    fn body(
        &self,
        point_device: impl Fn(usize) -> String,
        gap_device: impl Fn(usize) -> String,
    ) -> Vec<u8> {
        let base = Self::base_ms();
        let locations: Vec<Value> = self
            .points
            .iter()
            .map(|&(i, s)| {
                let mut p = Map::new();
                p.insert("device_id".into(), json!(point_device(i)));
                p.insert("trackex_source".into(), json!("watch"));
                feature(-0.1, 51.5, &format!("{BASE}{s:02}Z"), p)
            })
            .collect();
        let gaps: Vec<Value> = self
            .gaps
            .iter()
            .map(|&(i, s, sub)| json!({"device_id": gap_device(i), "after_ms": base + s * 1000 + sub}))
            .collect();
        let mut body = json!({ "locations": locations });
        if !gaps.is_empty() {
            body["watch_privacy_gaps"] = Value::Array(gaps);
        }
        body.to_string().into_bytes()
    }
}

fn install(i: usize) -> String {
    INSTALLS[i].to_owned()
}

/// An install name that is no run token but that a point's `device_id` may still carry.
fn malformed_install() -> impl Strategy<Value = String> {
    prop_oneof![
        Just(String::new()),
        "[a-z]{65,70}",
        "[a-z]{1,4}[ /_.:é][a-z]{1,4}"
    ]
}

#[test]
fn ingest_routes_answer_ok_or_agreed_400_for_any_body() {
    route_property(
        (jsonish_bytes(), any::<bool>()),
        |f, (bytes, gaps_route)| {
            let path = if gaps_route {
                WATCH_GAPS_PATH
            } else {
                "/v1/ingest/overland"
            };
            let (status, reply) = f.post(path, bytes);
            assert_route_outcome(status, &reply)
        },
    );
}

#[test]
fn watch_gap_route_follows_the_carrier_rule() {
    route_property(gap_case(), |f, case| {
        let body = case.body(install, install);
        let (status, reply) = f.post(WATCH_GAPS_PATH, body.clone());
        assert_route_outcome(status, &reply)?;
        prop_assert_eq!(status == StatusCode::OK, case.acceptable(), "{}", reply);
        // The Overland route never takes a marker-bearing body; without markers it takes the
        // points and the gap route refuses them.
        let (status, reply) = f.post("/v1/ingest/overland", body);
        assert_route_outcome(status, &reply)?;
        prop_assert_eq!(status == StatusCode::OK, case.gaps.is_empty(), "{}", reply);
        Ok(())
    });
}

/// The marker alone is renamed, so no point carries it.
#[test]
fn watch_gap_with_an_unmatched_malformed_install_is_refused() {
    let case = gap_case().prop_filter("has markers", |c| !c.gaps.is_empty());
    route_property((case, malformed_install()), |f, (case, bad)| {
        let first = case.gaps[0].0;
        let body = case.body(
            install,
            |i| if i == first { bad.clone() } else { install(i) },
        );
        let (status, reply) = f.post(WATCH_GAPS_PATH, body);
        prop_assert_eq!(status, StatusCode::BAD_REQUEST, "{}", reply);
        Ok(())
    });
}

/// Marker and carrier name the same install, so only the name's form can refuse the batch.
#[test]
fn watch_gap_with_a_malformed_install_is_refused() {
    let marked = (gap_case(), 0..INSTALLS.len(), 0i64..19, 0i64..1000).prop_map(
        |(mut case, i, second, sub)| {
            case.points.push((i, second + 1));
            case.gaps = vec![(i, second, sub)];
            case
        },
    );
    route_property((marked, malformed_install()), |f, (case, bad)| {
        let marked = case.gaps[0].0;
        let renamed = |i: usize| {
            if i == marked { bad.clone() } else { install(i) }
        };
        let (status, reply) = f.post(WATCH_GAPS_PATH, case.body(install, install));
        prop_assert_eq!(status, StatusCode::OK, "{}", reply);
        let (status, reply) = f.post(WATCH_GAPS_PATH, case.body(renamed, renamed));
        prop_assert_eq!(status, StatusCode::BAD_REQUEST, "{}", reply);
        prop_assert_eq!(&reply["error"]["code"], "invalid_body");
        Ok(())
    });
}

/// Regression for HUB-FUZZ-1 (low on its own): the ingest decoder rounds some coordinates one ULP
/// away from the number the phone sent, because serde_json parses floats without its
/// `float_roundtrip` feature. Fixed by serde_json `float_roundtrip`.
#[test]
fn coordinates_decode_exactly() {
    let sent = -177.710_710_339_096_47_f64;
    let body = json!({"locations": [feature(sent, 0.0, "2026-06-14T11:00:00Z", Map::new())]});
    let points = parse_batch(body.to_string().as_bytes()).unwrap();
    assert_eq!(
        points[0].lon.to_bits(),
        sent.to_bits(),
        "{} != {sent}",
        points[0].lon
    );
}
