//! Interface 5 delete-keys (DEC-058, the import undo): `POST /v1/points/delete-keys` removes
//! exactly the named keys under device `import`, tombstones every one of them so a replay or a
//! batch still on its way cannot bring them back, breaks the line after the removed points,
//! keeps `day_index` right and clears the cached geometry of the affected days. Synthetic
//! coordinates only.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::format_utc_ms;
use rusqlite::{Connection, params};
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const UUID_A: &str = "0E3B6F8A-1C2D-4E5F-8A9B-0C1D2E3F4A5B";
const RUN_A: &str = "0E3B6F8A-1C2D-4E5F-8A9B-0C1D2E3F4A5B";
const RUN_B: &str = "7B1D2C3E-4F50-4A61-9B72-8C93A4B5C6D7";
const RUN_H: &str = "11111111-2222-4333-8444-555555555555";
const DAY: &str = "2026-06-14";

/// `(deleted, kept)` of an exact `{"deleted":n,"kept":m}` reply.
fn reply(body: &str) -> (u64, u64) {
    body.strip_prefix("{\"deleted\":")
        .and_then(|rest| rest.strip_suffix('}'))
        .and_then(|rest| rest.split_once(",\"kept\":"))
        .and_then(|(d, k)| Some((d.parse().ok()?, k.parse().ok()?)))
        .unwrap_or_else(|| panic!("not a delete-keys reply: {body}"))
}

/// A track of `n` points every 20 s from `start` (UTC ms) with the given source.
fn track(source: &str, start: i64, n: i64) -> Vec<Point> {
    (0..n)
        .map(|i| {
            let mut p = phone_point(start + i * 20_000, 50.0, 10.0 + i as f64 * 0.0005);
            p.source = source.into();
            p
        })
        .collect()
}

fn features(points: &[Point]) -> Vec<String> {
    points.iter().map(|p| feature(p, UUID_A)).collect()
}

/// Features of an import run: the phone's `trackex_import_run` token on every point.
fn run_features(points: &[Point], run: &str) -> Vec<String> {
    points
        .iter()
        .map(|p| {
            feature(p, UUID_A).replacen(
                "\"properties\":{",
                &format!("\"properties\":{{\"trackex_import_run\":\"{run}\","),
                1,
            )
        })
        .collect()
}

fn keys_body(source: &str, run: &str, points: &[Point]) -> String {
    let ts: Vec<String> = points
        .iter()
        .map(|p| format!("\"{}\"", format_utc_ms(ts_ms(p))))
        .collect();
    format!(
        r#"{{"source":"{source}","run":"{run}","timestamps":[{}]}}"#,
        ts.join(",")
    )
}

/// `POST /v1/points/delete-keys` with or without the hub's bearer; returns status and body.
async fn post_keys(hub: &Hub, body: &str, bearer: bool) -> (u16, String) {
    post(hub, "/v1/points/delete-keys", body, bearer).await
}

async fn post(hub: &Hub, path: &str, body: &str, bearer: bool) -> (u16, String) {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let mut head = format!(
        "POST {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nContent-Type: application/json\r\n",
        body.len()
    );
    if bearer {
        head.push_str(&format!("Authorization: Bearer {}\r\n", hub.bearer));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await.unwrap();
    // A refused request (401) may close the socket before the body is written or read.
    let _ = stream.write_all(body.as_bytes()).await;
    let mut raw = Vec::new();
    let _ = stream.read_to_end(&mut raw).await;
    let raw = String::from_utf8(raw).unwrap();
    let reply = raw.split_once("\r\n\r\n").unwrap().1.to_owned();
    (raw[9..12].parse().unwrap(), reply)
}

/// Undoes `points` as import run `run`; returns (deleted, kept).
async fn undo_run(hub: &Hub, source: &str, run: &str, points: &[Point]) -> (u64, u64) {
    let (status, body) = post_keys(hub, &keys_body(source, run, points), true).await;
    assert_eq!(status, 200, "{body}");
    reply(&body)
}

/// The rows deleted by a gpx undo that owns the keys (run A).
async fn undo(hub: &Hub, source: &str, points: &[Point]) -> u64 {
    let (deleted, kept) = undo_run(hub, source, RUN_A, points).await;
    assert_eq!(kept, 0);
    deleted
}

fn count(conn: &Connection, source: &str) -> i64 {
    conn.query_row(
        "SELECT count(*) FROM points WHERE source = ?1",
        params![source],
        |r| r.get(0),
    )
    .unwrap()
}

fn breaks(conn: &Connection, source: &str) -> Vec<i64> {
    let mut stmt = conn
        .prepare("SELECT ts_ms FROM points WHERE source = ?1 AND break_before = 1 ORDER BY ts_ms")
        .unwrap();
    stmt.query_map(params![source], |r| r.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

/// Phone tracking, a Health route at the very timestamps of import A, gpx import A and gpx
/// import B right after it.
struct Scene {
    phone: Vec<Point>,
    health: Vec<Point>,
    a: Vec<Point>,
    b: Vec<Point>,
}

async fn scene(hub: &Hub) -> Scene {
    let s = Scene {
        phone: track("phone", T0 - 3_600_000, 15),
        health: track("health", T0, 10),
        a: track("gpx", T0, 10),
        b: track("gpx", T0 + 200_000, 6),
    };
    let mut all = features(&s.phone);
    all.extend(run_features(&s.health, RUN_H));
    all.extend(run_features(&s.a, RUN_A));
    all.extend(run_features(&s.b, RUN_B));
    hub.ingest(&all).await;
    s
}

#[tokio::test]
async fn undo_removes_only_that_imports_points() {
    let hub = Hub::start("delete-keys-only").await;
    let s = scene(&hub).await;
    // Build the cached geometry and summary first, so the undo has something to clear.
    let _: Tracks = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level=0"))
        .await
        .json();
    let conn = hub.db();
    let geometry_rows = |conn: &Connection| -> i64 {
        conn.query_row(
            "SELECT count(*) FROM day_geometry WHERE day = ?1",
            params![DAY],
            |r| r.get(0),
        )
        .unwrap()
    };
    assert_eq!(geometry_rows(&conn), 4);

    assert_eq!(undo(&hub, "gpx", &s.a).await, 10);

    assert_eq!(count(&conn, "phone"), s.phone.len() as i64);
    assert_eq!(count(&conn, "health"), s.health.len() as i64);
    assert_eq!(count(&conn, "gpx"), s.b.len() as i64);
    let stored_gpx: Vec<i64> = {
        let mut stmt = conn
            .prepare("SELECT ts_ms FROM points WHERE source = 'gpx' ORDER BY ts_ms")
            .unwrap();
        stmt.query_map([], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(stored_gpx, s.b.iter().map(ts_ms).collect::<Vec<_>>());
    // B's first point followed a removed point in the gpx sequence; nothing else got a break.
    assert_eq!(breaks(&conn, "gpx"), [ts_ms(&s.b[0])]);
    assert!(breaks(&conn, "health").is_empty());
    assert!(breaks(&conn, "phone").is_empty());
    // Exactly A's keys are tombstoned, under `import`.
    let tombstoned: Vec<(String, i64, String)> = {
        let mut stmt = conn
            .prepare("SELECT device_id, ts_ms, source FROM deleted_keys ORDER BY ts_ms")
            .unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    let expected: Vec<(String, i64, String)> =
        s.a.iter()
            .map(|p| ("import".to_owned(), ts_ms(p), "gpx".to_owned()))
            .collect();
    assert_eq!(tombstoned, expected);
    // day_index follows; the day's geometry was cleared and rebuilds without A.
    let indexed: i64 = conn
        .query_row(
            "SELECT point_count FROM day_index WHERE day = ?1",
            params![DAY],
            |r| r.get(0),
        )
        .unwrap();
    let remaining = (s.phone.len() + s.health.len() + s.b.len()) as i64;
    assert_eq!(indexed, remaining);
    assert_eq!(geometry_rows(&conn), 0);
    let detail: Detail = hub.get(&format!("/v1/days/{DAY}")).await.json();
    assert_eq!(detail.points.len() as i64, remaining);
    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    assert_eq!(days.days[0].point_count as i64, remaining);
}

#[tokio::test]
async fn replay_after_undo_stays_deleted() {
    let hub = Hub::start("delete-keys-replay").await;
    let s = scene(&hub).await;
    assert_eq!(undo(&hub, "gpx", &s.a).await, 10);
    // The same import sent again (a retried batch, or a re-import from any install) is dropped.
    hub.ingest(&run_features(&s.a, RUN_A)).await;
    let conn = hub.db();
    assert_eq!(count(&conn, "gpx"), s.b.len() as i64);
    // A second undo is idempotent.
    assert_eq!(undo(&hub, "gpx", &s.a).await, 0);
    // A key named before its point arrives (the undo overtook a batch) is dropped on arrival.
    let late = track("gpx", T0 + 3_600_000, 4);
    assert_eq!(undo(&hub, "gpx", &late).await, 0);
    hub.ingest(&run_features(&late, RUN_A)).await;
    assert_eq!(count(&conn, "gpx"), s.b.len() as i64);
}

#[tokio::test]
async fn undo_never_reaches_tracking_or_another_source() {
    let hub = Hub::start("delete-keys-scope").await;
    let s = scene(&hub).await;
    // Health shares A's timestamps; a gpx undo leaves it, and a phone undo is refused.
    assert_eq!(undo(&hub, "gpx", &s.a).await, 10);
    let conn = hub.db();
    assert_eq!(count(&conn, "health"), s.health.len() as i64);
    let (status, body) = post_keys(&hub, &keys_body("phone", RUN_A, &s.phone), true).await;
    assert_eq!(status, 400, "{body}");
    assert!(body.contains("invalid_body"), "{body}");
    assert_eq!(count(&conn, "phone"), s.phone.len() as i64);
    let (status, _) = post_keys(&hub, &keys_body("gpx", RUN_B, &s.b), false).await;
    assert_eq!(status, 401);
    assert_eq!(count(&conn, "gpx"), s.b.len() as i64);
}

/// The contract fixtures: the import-sources batch, then the gpx undo fixture, then a replay.
#[tokio::test]
async fn contract_fixture_round_trip() {
    let hub = Hub::start("delete-keys-fixture").await;
    let batch = std::fs::read_to_string(
        repo_root().join("fixtures/overland/valid/overland-batch--import-sources.json"),
    )
    .unwrap();
    let undo_body = std::fs::read_to_string(
        repo_root().join("fixtures/hub/valid/delete-keys--gpx-import.json"),
    )
    .unwrap();
    let (status, body) = post(&hub, "/v1/ingest/overland", &batch, true).await;
    assert_eq!(status, 200, "{body}");
    let (status, body) = post_keys(&hub, &undo_body, true).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(reply(&body), (2, 0));
    let (status, body) = post(&hub, "/v1/ingest/overland", &batch, true).await;
    assert_eq!(status, 200, "{body}");
    let conn = hub.db();
    assert_eq!(count(&conn, "gpx"), 1);
    assert_eq!(count(&conn, "health"), 3);
    assert_eq!(count(&conn, "timeline"), 2);
    let tombstones: i64 = conn
        .query_row("SELECT count(*) FROM deleted_keys", [], |r| r.get(0))
        .unwrap();
    assert_eq!(tombstones, 3);
    assert_eq!(breaks(&conn, "gpx").len(), 1);
    for name in [
        "delete-keys--1001-timestamps",
        "delete-keys--empty",
        "delete-keys--phone-source",
        "delete-keys--offset-timestamp",
        "delete-keys--with-coordinates",
        "delete-keys--missing-run",
        "delete-keys--bad-run",
    ] {
        let body =
            std::fs::read_to_string(repo_root().join(format!("fixtures/hub/invalid/{name}.json")))
                .unwrap();
        let (status, reply) = post_keys(&hub, &body, true).await;
        assert_eq!(status, 400, "{name}: {reply}");
        assert!(reply.contains("invalid_body"), "{name}: {reply}");
    }
    let (status, body) = post_keys(
        &hub,
        &std::fs::read_to_string(
            repo_root().join("fixtures/hub/valid/delete-keys--health-1000.json"),
        )
        .unwrap(),
        true,
    )
    .await;
    assert_eq!(status, 200, "{body}");
}

/// The largest undo the contract allows tombstones every key it names, none of them stored yet.
#[tokio::test]
async fn a_maximum_size_undo_tombstones_every_key() {
    let hub = Hub::start("delete-keys-maximum").await;
    let read = |name: &str| std::fs::read_to_string(repo_root().join(name)).unwrap();
    let batch = read("fixtures/overland/valid/overland-batch--import-sources.json");
    let gpx_undo = read("fixtures/hub/valid/delete-keys--gpx-import.json");
    let health_undo = read("fixtures/hub/valid/delete-keys--health-1000.json");
    let named = |body: &str| -> Vec<i64> {
        let body: serde_json::Value = serde_json::from_str(body).unwrap();
        body["timestamps"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| {
                hub::api::ingest::parse_timestamp(t.as_str().unwrap())
                    .unwrap()
                    .0
            })
            .collect()
    };
    let health = named(&health_undo);
    assert_eq!(health.len(), 1000);
    let mut want: Vec<(String, String, i64)> =
        [("gpx", named(&gpx_undo)), ("health", health.clone())]
            .into_iter()
            .flat_map(|(source, keys)| {
                keys.into_iter()
                    .map(move |ts| ("import".to_owned(), source.to_owned(), ts))
            })
            .collect();
    want.sort();
    let conn = hub.db();
    let tombstones = || -> Vec<(String, String, i64)> {
        conn.prepare(
            "SELECT device_id, source, ts_ms FROM deleted_keys ORDER BY device_id, source, ts_ms",
        )
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
    };

    let (status, body) = post(&hub, "/v1/ingest/overland", &batch, true).await;
    assert_eq!(status, 200, "{body}");
    for (undo, expected) in [(&gpx_undo, (2, 0)), (&health_undo, (0, 0))] {
        let (status, body) = post_keys(&hub, undo, true).await;
        assert_eq!(status, 200, "{body}");
        assert_eq!(reply(&body), expected);
    }
    assert_eq!(tombstones(), want);

    // Replaying both undos and the batch changes nothing.
    for undo in [&gpx_undo, &health_undo] {
        let (status, body) = post_keys(&hub, undo, true).await;
        assert_eq!(status, 200, "{body}");
        assert_eq!(reply(&body), (0, 0));
    }
    let (status, body) = post(&hub, "/v1/ingest/overland", &batch, true).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(tombstones(), want);
    assert_eq!(count(&conn, "gpx"), 1);
    assert_eq!(count(&conn, "health"), 3);

    // The last key arrives late beside a point the undo did not name: only that one is stored.
    let last = *health.iter().max().unwrap();
    let mut late = track("health", last, 1);
    late.extend(track("health", last + 1000, 1));
    hub.ingest(&run_features(&late, RUN_H)).await;
    assert_eq!(count(&conn, "health"), 4);
    let stored = |ts: i64| -> i64 {
        conn.query_row(
            "SELECT count(*) FROM points WHERE source = 'health' AND ts_ms = ?1",
            params![ts],
            |r| r.get(0),
        )
        .unwrap()
    };
    assert_eq!((stored(last), stored(last + 1000)), (0, 1));
}

/// DEC-060: an undo carrying another run's token (or an old row with no token) deletes nothing,
/// tombstones nothing and reports the rows as kept.
#[tokio::test]
async fn undo_by_another_run_keeps_the_rows() {
    let hub = Hub::start("delete-keys-other-run").await;
    let s = scene(&hub).await;
    let conn = hub.db();
    assert_eq!(undo_run(&hub, "gpx", RUN_H, &s.a).await, (0, 10));
    assert_eq!(count(&conn, "gpx"), (s.a.len() + s.b.len()) as i64);
    // Rows of an older client carry no token: also kept.
    let old = track("gpx", T0 + 7_200_000, 3);
    hub.ingest(&features(&old)).await;
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &old).await, (0, 3));
    assert_eq!(
        count(&conn, "gpx"),
        (s.a.len() + s.b.len() + old.len()) as i64
    );
    let tombstones: i64 = conn
        .query_row("SELECT count(*) FROM deleted_keys", [], |r| r.get(0))
        .unwrap();
    assert_eq!(tombstones, 0);
    assert!(breaks(&conn, "gpx").is_empty());
    // A mixed request: keys of run A plus keys that were never stored.
    let mut mixed = s.a.clone();
    mixed.extend(track("gpx", T0 + 3_600_000, 2));
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &mixed).await, (10, 0));
    assert_eq!(count(&conn, "gpx"), (s.b.len() + old.len()) as i64);
    let tombstones: i64 = conn
        .query_row("SELECT count(*) FROM deleted_keys", [], |r| r.get(0))
        .unwrap();
    assert_eq!(tombstones, 12);
}

/// The run token is stored for import sources only and the first write wins.
#[tokio::test]
async fn import_run_is_stored_for_imports_only() {
    let hub = Hub::start("delete-keys-run-stored").await;
    let phone = track("phone", T0, 2);
    let gpx = track("gpx", T0, 2);
    let mut batch = run_features(&phone, RUN_A);
    batch.extend(run_features(&gpx, RUN_A));
    hub.ingest(&batch).await;
    hub.ingest(&run_features(&gpx, RUN_B)).await;
    let conn = hub.db();
    let runs = |source: &str| -> Vec<Option<String>> {
        let mut stmt = conn
            .prepare("SELECT import_run FROM points WHERE source = ?1 ORDER BY ts_ms")
            .unwrap();
        stmt.query_map(params![source], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(runs("phone"), [None, None]);
    assert_eq!(
        runs("gpx"),
        [Some(RUN_A.to_owned()), Some(RUN_A.to_owned())]
    );
    // A wrong type or pattern is a 400 and stores nothing.
    for bad in [
        "\"bad run\"",
        "7",
        "null",
        "\"\"",
        &format!("\"{}\"", "a".repeat(65)),
    ] {
        let f = feature(&gpx[0], UUID_A).replacen(
            "\"properties\":{",
            &format!("\"properties\":{{\"trackex_import_run\":{bad},"),
            1,
        );
        let body = format!("{{\"locations\":[{f}]}}");
        let (status, reply) = post(&hub, "/v1/ingest/overland", &body, true).await;
        assert_eq!(status, 400, "{bad}: {reply}");
        assert!(reply.contains("invalid_body"), "{bad}: {reply}");
    }
}

/// The number of gpx lines drawn for `DAY` at level 0 (breaks across tombstones are derived here).
fn gpx_lines(conn: &Connection) -> usize {
    let (lines, _) = hub::geo::day::cached_lines(conn, DAY, 0).unwrap();
    lines.iter().filter(|l| l.source == "gpx").count()
}

/// The gpx points of the `DAY` detail reply that carry `break_before`.
async fn detail_breaks(hub: &Hub) -> Vec<i64> {
    let detail: Detail = hub.get(&format!("/v1/days/{DAY}")).await.json();
    detail
        .points
        .iter()
        .filter(|p| p.source == "gpx" && p.break_before)
        .map(ts_ms)
        .collect()
}

async fn day_distance(hub: &Hub) -> f64 {
    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    days.days[0].distance_m
}

/// DEC-060 as amended: a point stored after an undo is drawn apart from the point before the gap,
/// with no stored break.
#[tokio::test]
async fn arriving_point_after_undone_keys_is_drawn_apart() {
    let hub = Hub::start("delete-keys-gap").await;
    let prefix = track("gpx", T0, 5);
    let undone = track("gpx", T0 + 100_000, 5);
    hub.ingest(&run_features(&prefix, RUN_B)).await;
    hub.ingest(&run_features(&undone, RUN_A)).await;
    assert_eq!(undo(&hub, "gpx", &undone).await, 5);
    // The rest of run B arrives later: its first point follows the removed keys.
    let later = track("gpx", T0 + 300_000, 3);
    hub.ingest(&run_features(&later, RUN_B)).await;
    let conn = hub.db();
    assert!(breaks(&conn, "gpx").is_empty());
    assert_eq!(gpx_lines(&conn), 2);
    assert_eq!(detail_breaks(&hub).await, [ts_ms(&later[0])]);
}

/// The reviewer's sequence: the undone span was the only stored one, then its right-hand
/// survivor arrives before its left-hand one. The two are still drawn apart.
#[tokio::test]
async fn reverse_order_survivors_of_an_undone_span_are_drawn_apart() {
    let hub = Hub::start("delete-keys-reverse").await;
    let left = track("gpx", T0, 3);
    let span = track("gpx", T0 + 60_000, 3);
    let right = track("gpx", T0 + 120_000, 3);
    hub.ingest(&run_features(&span, RUN_A)).await;
    assert_eq!(undo(&hub, "gpx", &span).await, 3);
    hub.ingest(&run_features(&right, RUN_B)).await;
    hub.ingest(&run_features(&left, RUN_B)).await;
    let conn = hub.db();
    assert_eq!(count(&conn, "gpx"), 6);
    assert!(breaks(&conn, "gpx").is_empty());
    assert_eq!(gpx_lines(&conn), 2);
    assert_eq!(detail_breaks(&hub).await, [ts_ms(&right[0])]);
}

/// The reviewer's sequence: a stored prefix, an undone span, then two survivors beyond the gap
/// in reverse order. Their edge stays; only the gap is broken.
#[tokio::test]
async fn two_survivors_beyond_the_gap_in_reverse_order_keep_their_edge() {
    let hub = Hub::start("delete-keys-reverse-pair").await;
    let prefix = track("gpx", T0, 3);
    let span = track("gpx", T0 + 60_000, 3);
    let beyond = track("gpx", T0 + 120_000, 2);
    hub.ingest(&run_features(&prefix, RUN_B)).await;
    hub.ingest(&run_features(&span, RUN_A)).await;
    assert_eq!(undo(&hub, "gpx", &span).await, 3);
    hub.ingest(&run_features(&beyond[1..], RUN_B)).await;
    hub.ingest(&run_features(&beyond[..1], RUN_B)).await;
    let conn = hub.db();
    assert!(breaks(&conn, "gpx").is_empty());
    // The prefix and the pair beyond the gap: two lines, the second one joining both survivors.
    assert_eq!(gpx_lines(&conn), 2);
    assert_eq!(detail_breaks(&hub).await, [ts_ms(&beyond[0])]);
}

/// An undo whose keys were never stored still splits the stored pair around them: the cached
/// geometry and the stored day summary are recomputed.
#[tokio::test]
async fn tombstones_alone_split_a_stored_pair_and_refresh_the_day() {
    let hub = Hub::start("delete-keys-tombstone-only").await;
    let left = track("gpx", T0, 3);
    let right = track("gpx", T0 + 120_000, 3);
    hub.ingest(&run_features(&left, RUN_B)).await;
    hub.ingest(&run_features(&right, RUN_B)).await;
    let conn = hub.db();
    assert_eq!(gpx_lines(&conn), 1);
    let joined = day_distance(&hub).await;
    let never_stored = track("gpx", T0 + 60_000, 3);
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &never_stored).await, (0, 0));
    assert_eq!(gpx_lines(&conn), 2);
    assert!(day_distance(&hub).await < joined);
    assert_eq!(detail_breaks(&hub).await, [ts_ms(&right[0])]);
}

/// The gpx lines drawn for `day` at level 0 (built and cached on first read).
fn gpx_lines_on(conn: &Connection, day: &str) -> usize {
    let (lines, _) = hub::geo::day::cached_lines(conn, day, 0).unwrap();
    lines.iter().filter(|l| l.source == "gpx").count()
}

/// Mixed UTC offsets near midnight: the stored point right after a new tombstone lies on the next
/// local day, while the pair the tombstone splits lies on the day before. The day of the previous
/// stored point is refreshed too.
#[tokio::test]
async fn tombstone_refreshes_the_day_of_the_previous_point_across_midnight() {
    let hub = Hub::start("delete-keys-midnight").await;
    // 2026-06-15T00:00:00Z.
    const MIDNIGHT: i64 = 1_781_481_600_000;
    // Each point 0.0005 degrees of longitude east per 10 s, so every edge has a length.
    let at = |ts: i64, offset: i32| {
        let mut p = track("gpx", ts, 1).remove(0);
        p.utc_offset_min = offset;
        p.lon = 10.0 + (ts - MIDNIGHT + 60_000) as f64 / 10_000.0 * 0.0005;
        p
    };
    // Local 2026-06-14 at UTC+0, local 2026-06-15 at UTC+1, then local 2026-06-14 at UTC-1.
    let before = [at(MIDNIGHT - 60_000, 0), at(MIDNIGHT - 30_000, 0)];
    let next = at(MIDNIGHT - 10_000, 60);
    let after = at(MIDNIGHT + 10_000, -60);
    let mut all = before.to_vec();
    all.extend([next, after]);
    hub.ingest(&run_features(&all, RUN_B)).await;
    let conn = hub.db();
    assert_eq!(gpx_lines_on(&conn, "2026-06-14"), 1);
    let days = |from: &str| format!("/v1/days?from={from}&to={from}");
    let summary: Days = hub.get(&days("2026-06-14")).await.json();
    let joined = summary.days[0].distance_m;

    let never_stored = [at(MIDNIGHT - 20_000, 0)];
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &never_stored).await, (0, 0));
    // The 2026-06-14 pair (second point, last point) straddles the tombstone: split and re-summed.
    assert_eq!(gpx_lines_on(&conn, "2026-06-14"), 1);
    let lines = hub::geo::day::cached_lines(&conn, "2026-06-14", 0)
        .unwrap()
        .0;
    assert!(lines.iter().all(|l| l.coordinates.len() == 2));
    let summary: Days = hub.get(&days("2026-06-14")).await.json();
    assert!(summary.days[0].distance_m < joined);
}

/// Issue #7 scene around 2026-06-15T00:00:00Z with mixed UTC offsets: local 2026-06-14 holds
/// gpx points at -60 s (UTC+0) and +20 s (UTC-1), local 2026-06-15 holds -30 s and +10 s (UTC+1).
/// A key between -30 s and +10 s has both UTC neighbours on 2026-06-15, yet it splits the
/// 2026-06-14 pair. The pair runs about 220 m north of the others, so no raw edge between them
/// comes near a 10 m circle around the -30 s point. Returns (2026-06-14 pair, the -30 s point,
/// the +10 s point).
fn split_scene() -> ([Point; 2], Point, Point) {
    const MIDNIGHT: i64 = 1_781_481_600_000;
    let at = |dt: i64, offset: i32| {
        let mut p = track("gpx", MIDNIGHT + dt, 1).remove(0);
        p.utc_offset_min = offset;
        p.lon = 10.0 + (dt + 60_000) as f64 / 10_000.0 * 0.0005;
        p
    };
    let north = |mut p: Point| {
        p.lat += 0.002;
        p
    };
    (
        [north(at(-60_000, 0)), north(at(20_000, -60))],
        at(-30_000, 60),
        at(10_000, 60),
    )
}

const SPLIT_DAYS: [&str; 2] = ["2026-06-14", "2026-06-15"];

/// The level-0 track and `GET /v1/days` replies of both scene days, building and storing their
/// caches on the way.
async fn day_replies(hub: &Hub) -> Vec<String> {
    let mut out = Vec::new();
    for day in SPLIT_DAYS {
        out.push(
            hub.get(&format!("/v1/tracks?period=day&at={day}&level=0"))
                .await
                .body,
        );
        out.push(hub.get(&format!("/v1/days?from={day}&to={day}")).await.body);
    }
    out
}

/// After a deletion with warmed caches, the replies equal a fresh computation from the points.
async fn assert_matches_fresh(hub: &Hub) {
    let warmed = day_replies(hub).await;
    let conn = hub.db();
    conn.execute_batch("DELETE FROM day_geometry; DELETE FROM day_summary;")
        .unwrap();
    assert_eq!(warmed, day_replies(hub).await);
    // The 2026-06-14 pair is split: no line left on that day.
    assert_eq!(gpx_lines_on(&conn, "2026-06-14"), 0);
}

#[tokio::test]
async fn tombstone_alone_refreshes_a_day_apart_from_its_neighbours() {
    let hub = Hub::start("delete-keys-apart-absent").await;
    let (pair, before, after) = split_scene();
    let mut all = pair.to_vec();
    all.extend([before, after]);
    hub.ingest(&run_features(&all, RUN_B)).await;
    assert_eq!(gpx_lines_on(&hub.db(), "2026-06-14"), 1);
    day_replies(&hub).await;
    // Never stored: between the two 2026-06-15 points in UTC order.
    let mut absent = split_scene().1;
    absent.timestamp = format_utc_ms(ts_ms(&absent) + 20_000);
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &[absent]).await, (0, 0));
    assert_matches_fresh(&hub).await;
}

#[tokio::test]
async fn removed_import_row_refreshes_a_day_apart_from_its_neighbours() {
    let hub = Hub::start("delete-keys-apart-removed").await;
    let (pair, undone, after) = split_scene();
    let mut kept = pair.to_vec();
    kept.push(after);
    hub.ingest(&run_features(&kept, RUN_B)).await;
    hub.ingest(&run_features(std::slice::from_ref(&undone), RUN_A))
        .await;
    day_replies(&hub).await;
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &[undone]).await, (1, 0));
    assert_matches_fresh(&hub).await;
}

#[tokio::test]
async fn delete_area_refreshes_a_day_apart_from_its_neighbours() {
    let hub = Hub::start("delete-area-apart").await;
    let (pair, inside, after) = split_scene();
    let mut all = pair.to_vec();
    all.extend([inside.clone(), after]);
    hub.ingest(&run_features(&all, RUN_B)).await;
    day_replies(&hub).await;
    let body = format!(
        r#"{{"lat":{},"lon":{},"radius_m":10}}"#,
        inside.lat, inside.lon
    );
    let (status, reply) = post(&hub, "/v1/points/delete-area", &body, true).await;
    assert_eq!((status, reply.as_str()), (200, r#"{"deleted":1}"#));
    assert_matches_fresh(&hub).await;
}

/// Two devices' points of one source share a timestamp across the 5000-point page boundary, after
/// a tombstone: only the first of them is split from the point before; the second, first on page
/// two, keeps its edge to the tied point that ends page one.
#[tokio::test]
async fn a_tied_point_opening_the_next_page_is_not_split_again() {
    let hub = Hub::start("delete-keys-page-tie").await;
    let start = T0 - 3 * 3_600_000;
    let mut a: Vec<Point> = (0..4999)
        .map(|i| phone_point(start + i * 1000, 50.0, 10.0 + i as f64 * 1e-6))
        .collect();
    let tied = start + 4999 * 1000 + 5000;
    a.push(phone_point(tied, 50.0, 10.01));
    let b = [phone_point(tied, 50.0, 10.01)];
    let mut conn = hub.db();
    insert_direct(&mut conn, &a, "a");
    insert_direct(&mut conn, &b, "b");
    conn.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('x', ?1, 'phone')",
        params![tied - 2000],
    )
    .unwrap();

    let first: Detail = hub.get(&format!("/v1/days/{DAY}")).await.json();
    assert_eq!(first.points.len(), 5000);
    let last = first.points.last().unwrap();
    assert_eq!(ts_ms(last), tied);
    assert!(last.break_before);
    assert_eq!(
        first.points.iter().filter(|p| p.break_before).count(),
        1,
        "only the point after the tombstone"
    );
    let cursor = first.cursor.unwrap();
    let second: Detail = hub
        .get(&format!("/v1/days/{DAY}?cursor={cursor}"))
        .await
        .json();
    assert_eq!(second.points.len(), 1);
    assert_eq!(ts_ms(&second.points[0]), tied);
    assert!(!second.points[0].break_before);
}

#[tokio::test]
async fn points_without_a_tombstone_between_them_stay_joined() {
    let hub = Hub::start("delete-keys-no-gap").await;
    let prefix = track("gpx", T0, 5);
    hub.ingest(&run_features(&prefix, RUN_B)).await;
    // Tombstones exist, but after the arriving points and in another source.
    let far = track("gpx", T0 + 3_600_000, 3);
    assert_eq!(undo_run(&hub, "gpx", RUN_A, &far).await, (0, 0));
    let health = track("health", T0 + 100_000, 1);
    assert_eq!(undo_run(&hub, "health", RUN_H, &health).await, (0, 0));
    let next = track("gpx", T0 + 100_000, 4);
    hub.ingest(&run_features(&next, RUN_B)).await;
    let conn = hub.db();
    assert!(breaks(&conn, "gpx").is_empty());
    assert_eq!(count(&conn, "gpx"), 9);
    assert_eq!(gpx_lines(&conn), 1);
    assert!(detail_breaks(&hub).await.is_empty());
}

/// The body must be an object and each timestamp must be exactly the schema's shape.
#[tokio::test]
async fn delete_keys_body_is_strict_over_http() {
    let hub = Hub::start("delete-keys-strict").await;
    let s = scene(&hub).await;
    for body in [
        r#"["gpx",["2026-06-14T07:00:00Z"]]"#,
        r#"["gpx","R1",["2026-06-14T07:00:00Z"]]"#,
        r#"{"source":"gpx","run":"R1","timestamps":["2026-06-14t07:00:00Z"]}"#,
        r#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00z"]}"#,
    ] {
        let (status, reply) = post_keys(&hub, body, true).await;
        assert_eq!(status, 400, "{body}: {reply}");
        assert!(reply.contains("invalid_body"), "{body}: {reply}");
    }
    assert_eq!(count(&hub.db(), "gpx"), (s.a.len() + s.b.len()) as i64);
}

/// Review round 2, blocker 1: on local day 2026-06-14 a Health fix sits between two phone fixes,
/// so the day draws no phone edge for a purge to check, and in phone order a fix of the next day
/// (+01:00) lies between them. Undoing the Health fix after the purge must not join the phone
/// fixes through the cleared circle, in tracks or in the day summary.
#[tokio::test]
async fn undo_after_a_purge_never_joins_through_the_cleared_circle() {
    let hub = Hub::start("delete-keys-purge-undo").await;
    let night = T0 + 45_000_000; // 23:30:00Z
    let at = |secs: i64, offset: i32, (x, y): (f64, f64), source: &str| {
        let (lat, lon) = unproject(50.0, 10.0, x, y);
        let mut p = phone_point(night + secs * 1_000, lat, lon);
        p.utc_offset_min = offset;
        p.source = source.into();
        p
    };
    let phone = [
        at(0, 0, (-300.0, 0.0), "phone"),
        at(200, 60, (0.0, 500.0), "phone"),
        at(400, 0, (300.0, 0.0), "phone"),
    ];
    let health = [at(200, 0, (0.0, 500.0), "health")];
    hub.ingest(&features(&phone)).await;
    hub.ingest(&run_features(&health, RUN_H)).await;
    let circle = Circle {
        lat: 50.0,
        lon: 10.0,
        radius_m: 100.0,
    };
    let (status, body) = post(
        &hub,
        "/v1/points/delete-area",
        r#"{"lat":50,"lon":10,"radius_m":100}"#,
        true,
    )
    .await;
    assert_eq!((status, body.as_str()), (200, r#"{"deleted":0}"#));
    assert_eq!(undo_run(&hub, "health", RUN_H, &health).await, (1, 0));
    for level in 0..4 {
        let t: Tracks = hub
            .get(&format!("/v1/tracks?period=day&at={DAY}&level={level}"))
            .await
            .json();
        assert_no_line_enters(&t, &circle, &format!("level {level}"));
    }
    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    assert_eq!((days.days[0].distance_m, days.days[0].duration_s), (0.0, 0));
}

/// A point an older hub stored in year 0000 is removed by the shared key fixture. An impossible
/// date in that year changes nothing, and no new point may be sent there.
#[tokio::test]
async fn a_year_zero_key_removes_an_old_point_and_no_new_one_gets_there() {
    let hub = Hub::start("delete-keys-year-zero").await;
    let fixture = |path: &str| std::fs::read_to_string(repo_root().join(path)).unwrap();
    let leap = fixture("fixtures/hub/valid/delete-keys--year-zero.json");
    let impossible = fixture("fixtures/hub/invalid/delete-keys--year-zero-bad-date.json");
    // 0000-02-29T12:00:00Z, 307 days less twelve hours before 0001-01-01.
    let ts = -62_135_596_800_000_i64 - 307 * 86_400_000 + 43_200_000;
    assert_eq!(format_utc_ms(ts), "0000-02-29T12:00:00Z");
    let conn = hub.db();
    // Ingest refuses such a point, so it goes straight into the store, as an older hub left it.
    conn.execute(
        "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
         horizontal_accuracy, speed, course, source, synthetic, break_before, keep, import_run)
         VALUES ('import', ?1, 0, '0000-02-29', 50.0, 10.0, 5.0, 5.0, -1.0, 'gpx', 0, 0, 0, 'R1')",
        params![ts],
    )
    .unwrap();
    let tombstones = |conn: &Connection| -> Vec<(String, i64, String)> {
        let mut stmt = conn
            .prepare("SELECT device_id, ts_ms, source FROM deleted_keys")
            .unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };

    let (status, body) = post_keys(&hub, &impossible, true).await;
    assert_eq!(status, 400, "{body}");
    assert!(body.contains("\"code\":\"invalid_body\""), "{body}");
    assert_eq!(count(&conn, "gpx"), 1);
    assert!(tombstones(&conn).is_empty());

    let (status, body) = post_keys(&hub, &leap, true).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(reply(&body), (1, 0));
    assert_eq!(count(&conn, "gpx"), 0);
    assert_eq!(
        tombstones(&conn),
        [("import".to_owned(), ts, "gpx".to_owned())]
    );

    // The same instant, and the shared year-zero batch, are still refused as new points.
    let same = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[10,50]},"properties":{"timestamp":"0000-02-29T12:00:00Z","trackex_source":"gpx","trackex_import_run":"R1"}}]}"#;
    let shared = fixture("fixtures/overland/invalid/overland-batch--utc-year-zero.json");
    for batch in [same, shared.as_str()] {
        let (status, body) = post(&hub, "/v1/ingest/overland", batch, true).await;
        assert_eq!(status, 400, "{body}");
        assert!(body.contains("\"code\":\"invalid_body\""), "{body}");
    }
    let points: i64 = conn
        .query_row("SELECT count(*) FROM points", [], |r| r.get(0))
        .unwrap();
    assert_eq!(points, 0);
}
