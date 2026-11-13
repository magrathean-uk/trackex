//! Interface 5 with interface 2: after a day deletion and after an area deletion, replaying every
//! batch that delivered the deleted points (as the phone's outbox may after a lost reply) adds
//! none of them back, and the points outside the deletion are unaffected.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::edge_circle_gap;
use rusqlite::Connection;
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const DAYS: [&str; 3] = ["2026-06-13", "2026-06-14", "2026-06-15"];

/// One raw HTTP request with the hub's bearer; returns status and body.
async fn send(hub: &Hub, method: &str, path: &str, body: &[u8]) -> (u16, String) {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nContent-Type: application/json\r\n\
         Authorization: Bearer {}\r\n\r\n",
        body.len(),
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let raw = String::from_utf8(raw).unwrap();
    let body = raw.split_once("\r\n\r\n").unwrap().1.to_owned();
    (raw[9..12].parse().unwrap(), body)
}

async fn detail(hub: &Hub, day: &str) -> Vec<Point> {
    hub.get(&format!("/v1/days/{day}"))
        .await
        .json::<Detail>()
        .points
}

async fn snapshot(hub: &Hub) -> Vec<(Vec<Point>, Tracks)> {
    let mut out = Vec::new();
    for day in DAYS {
        let t: Tracks = hub
            .get(&format!("/v1/tracks?period=day&at={day}&level=3"))
            .await
            .json();
        out.push((detail(hub, day).await, t));
    }
    out
}

fn count(conn: &Connection, table: &str) -> i64 {
    conn.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

fn inside(p: &Point, c: &Circle) -> bool {
    edge_circle_gap((p.lat, p.lon), (p.lat, p.lon), (c.lat, c.lon), c.radius_m) < 0.0
}

/// A track of `n` points every 20 s from `start` (UTC ms), eastward from `(lat, lon0)`.
fn track(source: &str, start: i64, n: i64, lat: f64, lon0: f64) -> Vec<Point> {
    (0..n)
        .map(|i| {
            let mut p = phone_point(start + i * 20_000, lat, lon0 + i as f64 * 0.0005);
            p.source = source.into();
            p
        })
        .collect()
}

#[tokio::test]
async fn replayed_batches_never_recreate_deleted_points() {
    let hub = Hub::start("replay-delete").await;
    // T0 is 2026-06-14T11:00:00Z; every point is at +01:00.
    let d13 = T0 - 86_400_000;
    let d15 = T0 + 86_400_000;
    // Batch 1: day 13 only (phone and watch). Batch 2: day 14, a phone track through the circle
    // and a health track beside it. Batch 3: a mix of day 13 and day 14 points that pass the
    // circle. Batch 4: day 15, far away; never deleted.
    let b1: Vec<Point> = track("phone", d13, 20, 50.0, 10.0)
        .into_iter()
        .chain(track("watch", d13 + 3_600_000, 10, 50.001, 10.0))
        .collect();
    let b2: Vec<Point> = track("phone", T0, 40, 50.02, 10.0)
        .into_iter()
        .chain(track("health", T0 + 600_000, 20, 50.0205, 10.004))
        .collect();
    let b3: Vec<Point> = track("phone", d13 + 7_200_000, 10, 50.0, 10.02)
        .into_iter()
        .chain(track("phone", T0 + 7_200_000, 20, 50.02, 10.0))
        .collect();
    let b4 = track("phone", d15, 15, 50.1, 10.0);
    let batches: Vec<Vec<String>> = [&b1, &b2, &b3, &b4]
        .iter()
        .map(|b| b.iter().map(|p| feature(p, "phone-1")).collect())
        .collect();
    for b in &batches {
        hub.ingest(b).await;
    }
    let total = count(&hub.db(), "points");
    assert_eq!(total, (b1.len() + b2.len() + b3.len() + b4.len()) as i64);

    // Day deletion, then replay of the two batches that delivered day 13.
    let (status, body) = send(&hub, "DELETE", "/v1/days/2026-06-13", b"").await;
    assert_eq!((status, body.as_str()), (200, r#"{"deleted":40}"#));
    let after_day = snapshot(&hub).await;
    assert!(after_day[0].0.is_empty());
    for b in [&batches[0], &batches[2]] {
        hub.ingest(b).await;
    }
    assert_eq!(snapshot(&hub).await, after_day, "replay changed a day");
    assert_eq!(count(&hub.db(), "points"), total - 40);

    // Area deletion around the middle of the day 14 phone track, then replay of the batches that
    // delivered the removed points.
    let c = Circle {
        lat: 50.02,
        lon: 10.0 + 10.0 * 0.0005,
        radius_m: 80.0,
    };
    let removed: Vec<&Point> = b2.iter().chain(&b3).filter(|p| inside(p, &c)).collect();
    assert!(removed.iter().any(|p| p.source == "health"));
    assert!(removed.iter().filter(|p| p.source == "phone").count() >= 4);
    let body = format!(
        r#"{{"lat":{},"lon":{},"radius_m":{}}}"#,
        c.lat, c.lon, c.radius_m
    );
    let (status, reply) = send(&hub, "POST", "/v1/points/delete-area", body.as_bytes()).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(reply, format!(r#"{{"deleted":{}}}"#, removed.len()));
    let after_area = snapshot(&hub).await;
    assert!(after_area[1].0.iter().all(|p| !inside(p, &c)));
    // Day 15 was never touched by either deletion.
    assert_eq!(after_area[2], after_day[2]);
    let keys = count(&hub.db(), "deleted_keys");
    assert_eq!(keys, 40 + removed.len() as i64);
    for b in [&batches[1], &batches[2]] {
        hub.ingest(b).await;
    }
    assert_eq!(snapshot(&hub).await, after_area, "replay changed a day");

    // Replaying everything once more still adds nothing and records no new key.
    for b in &batches {
        hub.ingest(b).await;
    }
    assert_eq!(snapshot(&hub).await, after_area);
    let conn = hub.db();
    assert_eq!(count(&conn, "points"), total - keys);
    assert_eq!(count(&conn, "deleted_keys"), keys);
}
