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
const DAY: &str = "2026-06-14";

/// `n` of an exact `{"deleted":n}` reply.
fn deleted(body: &str) -> u64 {
    body.strip_prefix("{\"deleted\":")
        .and_then(|rest| rest.strip_suffix('}'))
        .and_then(|n| n.parse().ok())
        .unwrap_or_else(|| panic!("not a deleted reply: {body}"))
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

fn keys_body(source: &str, points: &[Point]) -> String {
    let ts: Vec<String> = points
        .iter()
        .map(|p| format!("\"{}\"", format_utc_ms(ts_ms(p))))
        .collect();
    format!(r#"{{"source":"{source}","timestamps":[{}]}}"#, ts.join(","))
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
    stream.write_all(body.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let raw = String::from_utf8(raw).unwrap();
    let reply = raw.split_once("\r\n\r\n").unwrap().1.to_owned();
    (raw[9..12].parse().unwrap(), reply)
}

async fn undo(hub: &Hub, source: &str, points: &[Point]) -> u64 {
    let (status, body) = post_keys(hub, &keys_body(source, points), true).await;
    assert_eq!(status, 200, "{body}");
    deleted(&body)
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
    let mut all = s.phone.clone();
    all.extend(s.health.iter().cloned());
    all.extend(s.a.iter().cloned());
    all.extend(s.b.iter().cloned());
    hub.ingest(&features(&all)).await;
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
    hub.ingest(&features(&s.a)).await;
    let conn = hub.db();
    assert_eq!(count(&conn, "gpx"), s.b.len() as i64);
    // A second undo is idempotent.
    assert_eq!(undo(&hub, "gpx", &s.a).await, 0);
    // A key named before its point arrives (the undo overtook a batch) is dropped on arrival.
    let late = track("gpx", T0 + 3_600_000, 4);
    assert_eq!(undo(&hub, "gpx", &late).await, 0);
    hub.ingest(&features(&late)).await;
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
    let (status, body) = post_keys(&hub, &keys_body("phone", &s.phone), true).await;
    assert_eq!(status, 400, "{body}");
    assert!(body.contains("invalid_body"), "{body}");
    assert_eq!(count(&conn, "phone"), s.phone.len() as i64);
    let (status, _) = post_keys(&hub, &keys_body("gpx", &s.b), false).await;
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
    assert_eq!(deleted(&body), 2);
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
