//! Interface 2 conformance: every valid file in `fixtures/overland/valid/` is replayed twice
//! (the second replay adds no row) and every invalid file once (nothing is stored), plus the
//! deleted-key, mixed-batch, size and timestamp rules.

use std::collections::HashSet;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};

use hub::api::ApiState;
use hub::api::ingest::{WATCH_GAPS_PATH, parse_timestamp};
use hub::auth::token;
use hub::store::{Store, invitations};
use rusqlite::Connection;
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// 2026-06-14T11:00:00Z.
const T0: i64 = 1_781_434_800_000;
const OK: &str = r#"{"result":"ok"}"#;
const PATH: &str = "/v1/ingest/overland";

struct Hub {
    dir: PathBuf,
    addr: SocketAddr,
    bearer: String,
    server: tokio::task::JoinHandle<()>,
}

impl Hub {
    /// A hub on a fresh database with one paired device.
    async fn start(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-ingest-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("hub.sqlite");
        drop(Store::open(&db).unwrap());
        let state = ApiState::with_clock(db.clone(), std::sync::Arc::new(|| T0));
        let app = hub::cli::app_with(state, db);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        let mut hub = Self {
            dir,
            addr,
            bearer: String::new(),
            server,
        };
        let code = token::new_secret();
        invitations::insert_invitation(
            &hub.db(),
            &token::sha256(code.as_bytes()),
            T0,
            T0 + 3_600_000,
        )
        .unwrap();
        let body = format!(r#"{{"code":"{code}","device_name":"conformance"}}"#);
        let reply = hub.post("/v1/pair", None, body.as_bytes()).await;
        assert_eq!(reply.status, 200, "{}", reply.body);
        let key = "\"token\":\"";
        let start = reply.body.find(key).unwrap() + key.len();
        let end = reply.body[start..].find('"').unwrap() + start;
        hub.bearer = reply.body[start..end].to_owned();
        hub
    }

    fn db(&self) -> Connection {
        Connection::open(self.dir.join("hub.sqlite")).unwrap()
    }

    async fn ingest(&self, body: &[u8]) -> Reply {
        self.post(PATH, Some(&self.bearer), body).await
    }

    async fn post(&self, path: &str, bearer: Option<&str>, body: &[u8]) -> Reply {
        let mut stream = TcpStream::connect(self.addr).await.unwrap();
        let mut head = format!(
            "POST {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
             Content-Type: application/json\r\nContent-Length: {}\r\n",
            body.len()
        );
        if let Some(t) = bearer {
            head.push_str(&format!("Authorization: Bearer {t}\r\n"));
        }
        head.push_str("\r\n");
        stream.write_all(head.as_bytes()).await.unwrap();
        // The hub may answer and close before reading an oversized body.
        let _ = stream.write_all(body).await;
        let mut raw = Vec::new();
        let _ = stream.read_to_end(&mut raw).await;
        let raw = String::from_utf8_lossy(&raw).into_owned();
        let status = raw[9..12].parse().unwrap();
        let (headers, body) = raw.split_once("\r\n\r\n").unwrap();
        Reply {
            status,
            content_type: headers
                .lines()
                .find_map(|l| {
                    l.to_ascii_lowercase()
                        .strip_prefix("content-type: ")
                        .map(str::to_owned)
                })
                .unwrap_or_default(),
            body: body.to_owned(),
        }
    }

    fn count(&self, sql: &str) -> i64 {
        self.db().query_row(sql, [], |r| r.get(0)).unwrap()
    }

    fn points(&self) -> i64 {
        self.count("SELECT count(*) FROM points")
    }

    /// Every stored column of every point, in key order.
    fn dump(&self) -> String {
        self.db()
            .query_row(
                "SELECT coalesce(group_concat(row, char(10)), '') FROM (SELECT device_id || '|' ||
                 ts_ms || '|' || utc_offset_min || '|' || day || '|' || lat || '|' || lon || '|' ||
                 quote(altitude) || '|' || horizontal_accuracy || '|' || speed || '|' || course ||
                 '|' || source || '|' || quote(event) || '|' || synthetic || '|' || break_before ||
                 '|' || keep || '|' || quote(import_run) AS row FROM points ORDER BY device_id, ts_ms, source)",
                [],
                |r| r.get(0),
            )
            .unwrap()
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
    content_type: String,
    body: String,
}

impl Reply {
    fn assert_ok(&self) {
        assert_eq!(self.status, 200, "{}", self.body);
        assert_eq!(self.body, OK);
        assert!(self.content_type.starts_with("application/json"));
    }

    fn assert_error(&self, status: u16, code: &str) {
        assert_eq!(self.status, status, "{}", self.body);
        assert!(
            self.body
                .starts_with(&format!(r#"{{"error":{{"code":"{code}","message":""#)),
            "{}",
            self.body
        );
        assert!(self.body.ends_with("\"}}"), "{}", self.body);
    }
}

/// The fixture fields this test reads, independently of the hub's parser.
#[derive(Deserialize)]
struct Batch {
    locations: Vec<Feature>,
}

#[derive(Deserialize)]
struct Feature {
    properties: Props,
}

#[derive(Deserialize)]
struct Props {
    timestamp: String,
    device_id: Option<String>,
    trackex_source: Option<String>,
    trackex_event: Option<String>,
    #[serde(default)]
    trackex_synthetic: bool,
    #[serde(default)]
    trackex_break: bool,
    #[serde(default)]
    trackex_keep: bool,
}

/// Expected counts of a valid fixture.
#[derive(Debug, Default, PartialEq, Eq)]
struct Expected {
    rows: i64,
    synthetic: i64,
    break_before: i64,
    keep: i64,
    arrived: i64,
    left: i64,
    overland: i64,
}

fn expected(bytes: &[u8]) -> Expected {
    let batch = axum::Json::<Batch>::from_bytes(bytes).unwrap().0.locations;
    let keys: HashSet<_> = batch
        .iter()
        .map(|f| {
            let p = &f.properties;
            // Imports are keyed under `import` whatever device_id they carry (DEC-054).
            let import = matches!(
                p.trackex_source.as_deref(),
                Some("health" | "gpx" | "timeline")
            );
            (
                if import {
                    Some("import".to_owned())
                } else {
                    p.device_id.clone()
                },
                p.timestamp.clone(),
                p.trackex_source.clone(),
            )
        })
        .collect();
    assert_eq!(keys.len(), batch.len(), "fixture repeats a key");
    let n =
        |pred: &dyn Fn(&Props) -> bool| batch.iter().filter(|f| pred(&f.properties)).count() as i64;
    Expected {
        rows: batch.len() as i64,
        synthetic: n(&|p| p.trackex_synthetic),
        break_before: n(&|p| p.trackex_break),
        keep: n(&|p| p.trackex_keep),
        arrived: n(&|p| p.trackex_event.as_deref() == Some("arrived")),
        left: n(&|p| p.trackex_event.as_deref() == Some("left")),
        overland: n(&|p| p.trackex_source.as_deref().is_none_or(|s| s == "overland")),
    }
}

/// The counts of the stored points, from one snapshot; all zero for an empty table.
fn stored(hub: &Hub) -> Expected {
    hub.db()
        .query_row(
            "SELECT count(*),
                    count(*) FILTER (WHERE synthetic = 1),
                    count(*) FILTER (WHERE break_before = 1),
                    count(*) FILTER (WHERE keep = 1),
                    count(*) FILTER (WHERE event = 'arrived'),
                    count(*) FILTER (WHERE event = 'left'),
                    count(*) FILTER (WHERE source = 'overland')
             FROM points",
            [],
            |r| {
                Ok(Expected {
                    rows: r.get(0)?,
                    synthetic: r.get(1)?,
                    break_before: r.get(2)?,
                    keep: r.get(3)?,
                    arrived: r.get(4)?,
                    left: r.get(5)?,
                    overland: r.get(6)?,
                })
            },
        )
        .unwrap()
}

fn fixtures(kind: &str) -> Vec<PathBuf> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../fixtures/overland")
        .join(kind);
    let mut files: Vec<_> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .collect();
    files.sort();
    assert!(!files.is_empty(), "no fixtures in {}", dir.display());
    files
}

fn name(path: &Path) -> String {
    path.file_stem().unwrap().to_string_lossy().into_owned()
}

#[tokio::test]
async fn overland_valid_fixtures_store_once_and_replay_adds_nothing() {
    for path in fixtures("valid") {
        let name = name(&path);
        let bytes = std::fs::read(&path).unwrap();
        let want = expected(&bytes);
        let hub = Hub::start(&name).await;
        assert_eq!(stored(&hub), Expected::default(), "{name}: empty hub");

        hub.ingest(&bytes).await.assert_ok();
        assert_eq!(stored(&hub), want, "{name}: first replay");
        let first = hub.dump();

        hub.ingest(&bytes).await.assert_ok();
        assert_eq!(stored(&hub), want, "{name}: second replay");
        assert_eq!(hub.dump(), first, "{name}: second replay changed a row");
    }
}

/// The dump the replay checks compare covers import ownership, so a change of nothing else shows.
#[tokio::test]
async fn overland_dump_tells_apart_a_change_of_import_ownership_alone() {
    let hub = Hub::start("ownership").await;
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../fixtures/overland/valid/overland-batch--import-sources.json");
    let bytes = std::fs::read(path).unwrap();
    hub.ingest(&bytes).await.assert_ok();
    let first = hub.dump();
    hub.ingest(&bytes).await.assert_ok();
    assert_eq!(hub.dump(), first);
    let cleared = hub
        .db()
        .execute(
            "UPDATE points SET import_run = NULL WHERE import_run IS NOT NULL",
            [],
        )
        .unwrap();
    assert_eq!(cleared, 3);
    assert_ne!(hub.dump(), first);
}

#[tokio::test]
async fn overland_invalid_fixtures_reject_and_store_nothing() {
    for path in fixtures("invalid") {
        let name = name(&path);
        let hub = Hub::start(&name).await;
        let reply = hub.ingest(&std::fs::read(&path).unwrap()).await;
        let code = if name.ends_with("--1001-features") {
            "too_many_features"
        } else {
            "invalid_body"
        };
        reply.assert_error(400, code);
        assert_eq!(hub.points(), 0, "{name} stored a point");
    }
}

fn feature(ts: &str, lon: f64, lat: f64, extra: &str) -> String {
    format!(
        r#"{{"type":"Feature","geometry":{{"type":"Point","coordinates":[{lon},{lat}]}},"properties":{{"timestamp":"{ts}","device_id":"d1","trackex_source":"phone"{extra}}}}}"#
    )
}

fn batch(features: &[String]) -> Vec<u8> {
    format!(r#"{{"locations":[{}]}}"#, features.join(",")).into_bytes()
}

#[tokio::test]
async fn overland_duplicate_member_names_reject_the_batch_at_any_depth() {
    let hub = Hub::start("duplicates").await;
    let good = feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, "");
    for body in [
        // An ignored property named twice.
        batch(&[feature(
            "2026-06-15T09:00:00+01:00",
            10.0,
            50.0,
            r#","wifi":"a","wifi":"b""#,
        )]),
        // An ignored top-level member named twice.
        format!(r#"{{"trip":1,"locations":[{good}],"trip":2}}"#).into_bytes(),
        // A duplicate inside a nested ignored object.
        batch(&[feature(
            "2026-06-15T09:00:00+01:00",
            10.0,
            50.0,
            r#","x":{"y":1,"y":2}"#,
        )]),
    ] {
        hub.ingest(&body).await.assert_error(400, "invalid_body");
    }
    assert_eq!(hub.points(), 0);
}

#[tokio::test]
async fn overland_one_invalid_feature_rejects_the_whole_batch() {
    let hub = Hub::start("mixed").await;
    let good = feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, "");
    for bad in [
        feature("2026-06-15T09:00:10+01:00", 10.0, 90.5, ""),
        feature("2026-06-15T09:00:10+01:00", -180.1, 50.0, ""),
        feature("2026-06-15T25:00:10+01:00", 10.0, 50.0, ""),
        feature("2026-06-15T09:00:10+15:00", 10.0, 50.0, ""),
        feature("2026-06-15T09:00:10+01:00", 10.0, 50.0, r#","speed":null"#),
        feature(
            "2026-06-15T09:00:10+01:00",
            10.0,
            50.0,
            r#","trackex_keep":1"#,
        ),
    ] {
        hub.ingest(&batch(&[good.clone(), bad.clone()]))
            .await
            .assert_error(400, "invalid_body");
        assert_eq!(hub.points(), 0, "stored part of a batch with {bad}");
    }
    hub.ingest(&batch(&[good])).await.assert_ok();
    assert_eq!(hub.points(), 1);
}

#[tokio::test]
async fn overland_deleted_keys_are_dropped_and_the_rest_stored() {
    let hub = Hub::start("deleted").await;
    // 2026-06-15T08:00:10Z, the key of the second feature below.
    hub.db()
        .execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('d1', ?1, 'phone')",
            [1_781_510_410_000_i64],
        )
        .unwrap();
    let body = batch(&[
        feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, ""),
        feature(
            "2026-06-15T09:00:10+01:00",
            10.001,
            50.0,
            r#","trackex_break":true"#,
        ),
        feature(
            "2026-06-15T08:00:20Z",
            10.002,
            50.0,
            r#","trackex_keep":true"#,
        ),
    ]);
    for _ in 0..2 {
        hub.ingest(&body).await.assert_ok();
        assert_eq!(hub.points(), 2);
        assert_eq!(
            hub.count("SELECT count(*) FROM points WHERE ts_ms = 1781510410000"),
            0,
            "a deleted point was recreated"
        );
        assert_eq!(hub.count("SELECT sum(keep) FROM points"), 1);
        // Breaks across a deleted key are derived when geometry is drawn, never stored (DEC-060).
        assert_eq!(hub.count("SELECT sum(break_before) FROM points"), 0);
    }
}

#[tokio::test]
async fn overland_first_feature_with_a_key_wins_and_only_a_break_is_merged() {
    let hub = Hub::start("first-wins").await;
    hub.ingest(&batch(&[
        feature(
            "2026-06-15T09:00:00+01:00",
            10.0,
            50.0,
            r#","trackex_keep":true"#,
        ),
        // The same instant written with another offset is the same key; its break is merged into
        // the stored point, nothing else is.
        feature(
            "2026-06-15T08:00:00Z",
            11.0,
            51.0,
            r#","trackex_break":true"#,
        ),
    ]))
    .await
    .assert_ok();
    hub.ingest(&batch(&[feature(
        "2026-06-15T09:00:00+01:00",
        12.0,
        52.0,
        "",
    )]))
    .await
    .assert_ok();
    assert_eq!(
        hub.dump(),
        "d1|1781510400000|60|2026-06-15|50.0|10.0|NULL|-1.0|-1.0|-1.0|phone|NULL|0|1|1|NULL"
    );
}

#[tokio::test]
async fn overland_maps_defaults_offsets_and_unknown_values() {
    let hub = Hub::start("mapping").await;
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../fixtures/overland/valid/overland-batch--minimal-and-unknown-properties.json");
    hub.ingest(&std::fs::read(path).unwrap()).await.assert_ok();
    hub.ingest(&batch(&[feature(
        "2026-06-15T08:00:00-0230",
        10.0,
        50.0,
        r#","speed":-3.5,"horizontal_accuracy":-0.5,"course":-2,"altitude":-12.5,"trackex_synthetic":true,"trackex_event":"arrived""#,
    )]))
    .await
    .assert_ok();
    assert_eq!(
        hub.dump(),
        [
            "|1781567999000|0|2026-06-15|51.5072|-0.1276|NULL|-1.0|-1.0|-1.0|overland|NULL|0|0|0|NULL",
            "|1781568001250|0|2026-06-16|51.5073|-0.1277|NULL|-1.0|-1.0|-1.0|overland|NULL|0|0|0|NULL",
            "d1|1781519400000|-150|2026-06-15|50.0|10.0|-12.5|-1.0|-1.0|-1.0|phone|'arrived'|1|0|0|NULL",
        ]
        .join("\n")
    );
}

#[tokio::test]
async fn overland_ingest_clears_the_cached_geometry_of_affected_days() {
    let hub = Hub::start("geometry").await;
    for day in ["2026-06-15", "2026-06-16"] {
        hub.db()
            .execute(
                "INSERT INTO day_geometry (day, level, geojson, vertex_count) VALUES (?1, 0, '{}', 0)",
                [day],
            )
            .unwrap();
    }
    hub.ingest(&batch(&[feature(
        "2026-06-15T09:00:00+01:00",
        10.0,
        50.0,
        "",
    )]))
    .await
    .assert_ok();
    assert_eq!(
        hub.count("SELECT count(*) FROM day_geometry WHERE day = '2026-06-15'"),
        0
    );
    assert_eq!(
        hub.count("SELECT count(*) FROM day_geometry WHERE day = '2026-06-16'"),
        1
    );
}

#[tokio::test]
async fn overland_refuses_more_than_1000_features_and_bodies_above_4_mib() {
    let hub = Hub::start("limits").await;
    let one = feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, "");
    let many: Vec<String> = (0..1001).map(|_| one.clone()).collect();
    hub.ingest(&batch(&many))
        .await
        .assert_error(400, "too_many_features");
    let mut huge = batch(&[one]);
    huge.splice(1..1, std::iter::repeat_n(b' ', 4 * 1024 * 1024));
    hub.ingest(&huge)
        .await
        .assert_error(413, "payload_too_large");
    assert_eq!(hub.points(), 0);
}

#[tokio::test]
async fn overland_needs_a_bearer() {
    let hub = Hub::start("bearer").await;
    let body = batch(&[feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, "")]);
    hub.post(PATH, None, &body)
        .await
        .assert_error(401, "unauthorized");
    assert_eq!(hub.points(), 0);
}

#[test]
fn overland_timestamp_forms_and_edge_cases() {
    let base = 1_781_510_400_000; // 2026-06-15T08:00:00Z
    for (s, want) in [
        ("2026-06-15T08:00:00Z", (base, 0)),
        ("2026-06-15t08:00:00z", (base, 0)),
        ("2026-06-15T09:00:00+01:00", (base, 60)),
        ("2026-06-15T09:00:00+0100", (base, 60)),
        ("2026-06-15T09:00:00+01", (base, 60)),
        ("2026-06-15T05:30:00-02:30", (base, -150)),
        ("2026-06-15T08:00:00.9Z", (base + 900, 0)),
        ("2026-06-15T08:00:00.123999Z", (base + 123, 0)),
        ("2026-06-15T22:00:00+14:00", (base, 840)),
        ("2026-06-14T18:00:00-14:00", (base, -840)),
        ("2024-02-29T00:00:00Z", (1_709_164_800_000, 0)),
        ("2000-02-29T00:00:00Z", (951_782_400_000, 0)),
        ("1970-01-01T00:00:00Z", (0, 0)),
    ] {
        assert_eq!(parse_timestamp(s), Ok(want), "{s}");
    }
    for s in [
        "",
        "2026-06-15T08:00:00",
        "2026-06-15 08:00:00Z",
        "2026-06-15T08:00Z",
        "2026-06-15T08:00:00.Z",
        "2026-06-15T08:00:00+1:00",
        "2026-06-15T08:00:00+01:0",
        "2026-06-15T08:00:00+01:60",
        "2026-06-15T08:00:00+14:01",
        "2026-06-15T08:00:00Z ",
        "2026-6-15T08:00:00Z",
        "2026-06-15T08:00:60Z",
        "2026-06-15T24:00:00Z",
        "2026-06-15T08:60:00Z",
        "2026-02-29T00:00:00Z",
        "1900-02-29T00:00:00Z",
        "2026-13-01T00:00:00Z",
        "2026-00-01T00:00:00Z",
        "2026-04-31T00:00:00Z",
        "2026-06-00T00:00:00Z",
        "+026-06-15T08:00:00Z",
        "2026-06-15T08:00:00+01:00:00",
        // H3 (review 1209): instants outside 0000-01-01Z..=9999-12-31T23:59:59.999Z, which the
        // hub could not echo as a four-digit year nor name in a key deletion.
        "0000-01-01T05:00:00+14:00",
        "0000-01-01T00:00:00.000+00:01",
        "9999-12-31T23:59:59.999-00:01",
        "9999-12-31T20:00:00-14:00",
    ] {
        assert!(parse_timestamp(s).is_err(), "{s:?} accepted");
    }
    // The edges themselves stay valid. Year 0000 is for key deletions: ingest refuses such a point.
    for s in [
        "0000-01-01T00:00:00Z",
        "0000-01-01T14:00:00+14:00",
        "9999-12-31T23:59:59.999Z",
        "9999-12-31T09:59:59.999-14:00",
    ] {
        assert!(parse_timestamp(s).is_ok(), "{s:?} refused");
    }
}

/// Review residual: Serde's struct visitors also decode positional arrays; the schema says
/// objects, at every level the hub reads.
#[tokio::test]
async fn overland_refuses_positional_arrays_at_every_object_position() {
    let hub = Hub::start("positional").await;
    let good = feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, "");
    for body in [
        // The batch, a feature, its geometry and its properties as arrays.
        format!("[[{good}]]"),
        r#"{"locations":[["Feature",{"type":"Point","coordinates":[10,50]},{"timestamp":"2026-06-15T09:00:00+01:00"}]]}"#.to_owned(),
        r#"{"locations":[{"type":"Feature","geometry":["Point",[10,50]],"properties":{"timestamp":"2026-06-15T09:00:00+01:00"}}]}"#.to_owned(),
        r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[10,50]},"properties":["2026-06-15T09:00:00+01:00"]}]}"#.to_owned(),
    ] {
        hub.ingest(body.as_bytes())
            .await
            .assert_error(400, "invalid_body");
    }
    assert_eq!(hub.points(), 0);
    hub.ingest(&batch(&[good])).await.assert_ok();

    // A Watch gap on its own route, with a later point of its install: the object form is taken,
    // the same values as an array are refused and store nothing.
    let later = feature("2026-06-14T11:00:40Z", 10.0, 50.0, "")
        .replace("\"d1\"", "\"watch-a\"")
        .replace("\"phone\"", "\"watch\"");
    let after = T0 + 20_000;
    let gap_batch =
        |gap: String| format!(r#"{{"locations":[{later}],"watch_privacy_gaps":[{gap}]}}"#);
    let array = gap_batch(format!(r#"["watch-a",{after}]"#));
    let object = gap_batch(format!(r#"{{"device_id":"watch-a","after_ms":{after}}}"#));
    let gaps = || hub.count("SELECT count(*) FROM watch_privacy_gap");
    hub.post(WATCH_GAPS_PATH, Some(&hub.bearer), array.as_bytes())
        .await
        .assert_error(400, "invalid_body");
    assert_eq!((hub.points(), gaps()), (1, 0));
    hub.post(WATCH_GAPS_PATH, Some(&hub.bearer), object.as_bytes())
        .await
        .assert_ok();
    assert_eq!((hub.points(), gaps()), (2, 1));
}

/// Review residual: a message that repeats request text stays inside the error schema's
/// 1,024 characters, so the phone still reads the code and reason.
#[tokio::test]
async fn overland_error_messages_stay_within_the_schema_limit() {
    let hub = Hub::start("long-message").await;
    let long = "x".repeat(100_000);
    let plain = feature("2026-06-15T09:00:00+01:00", 10.0, 50.0, "");
    for body in [
        plain.replace("\"phone\"", &format!("\"{long}\"")),
        feature(
            "2026-06-15T09:00:00+01:00",
            10.0,
            50.0,
            &format!(r#","trackex_event":"{long}""#),
        ),
        plain.replace("\"Feature\"", &format!("\"{long}\"")),
    ] {
        let reply = hub.ingest(&batch(&[body])).await;
        reply.assert_error(400, "invalid_body");
        let value: serde_json::Value = serde_json::from_str(&reply.body).unwrap();
        let message = value["error"]["message"].as_str().unwrap();
        assert!(message.chars().count() <= 1024, "{}", message.len());
        assert!(message.starts_with("locations[0]: "), "{message}");
    }
    let reply = hub
        .ingest(&batch(&[feature(&format!("{long}Z"), 10.0, 50.0, "")]))
        .await;
    reply.assert_error(400, "invalid_body");
    assert!(reply.body.len() < 1200, "{}", reply.body.len());
}

/// Review residual: a body stream that fails is not the permanent 413 size refusal.
#[tokio::test]
async fn overland_reports_a_failed_body_stream_as_invalid_body_not_too_large() {
    let hub = Hub::start("stream-failure").await;
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "POST {PATH} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Type: application/json\r\nContent-Length: 5000\r\nAuthorization: Bearer {}\r\n\r\n",
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(b"{\"locations\":[").await.unwrap();
    stream.shutdown().await.unwrap();
    let mut raw = Vec::new();
    let _ = stream.read_to_end(&mut raw).await;
    let raw = String::from_utf8_lossy(&raw).into_owned();
    assert!(!raw.is_empty(), "the hub closed without a reply");
    assert!(!raw.starts_with("HTTP/1.1 413"), "{raw}");
    assert!(raw.starts_with("HTTP/1.1 400"), "{raw}");
    assert!(raw.contains("invalid_body"), "{raw}");
    assert_eq!(hub.points(), 0);
}
