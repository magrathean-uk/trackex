//! Interface 5 deletion: `POST /v1/points/delete-area` reproduces the hand-computed fixture day
//! (count, flags, totals and tracks), removes every point inside the circle and leaves the rest,
//! records the deleted keys, refuses radii outside 10 to 5000 m and stores nothing about the
//! circle; `DELETE /v1/days/{date}` removes only that local day.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::{KEEP_MARGIN_M, edge_circle_gap};
use rusqlite::Connection;
use serde::Deserialize;
use std::io;
use std::path::Path;
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const DAY: &str = "2026-06-14";

#[derive(Debug, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct DeletedReply {
    deleted: u64,
}

/// One raw HTTP request with the hub's bearer (or none).
#[derive(Debug, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct ErrorReply {
    error: ErrorDetail,
}

#[derive(Debug, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct ErrorDetail {
    code: String,
    message: String,
}

async fn send(hub: &Hub, method: &str, path: &str, body: &[u8], bearer: bool) -> Reply {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let mut head = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nContent-Type: application/json\r\n",
        body.len()
    );
    if bearer {
        head.push_str(&format!("Authorization: Bearer {}\r\n", hub.bearer));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let raw = String::from_utf8(raw).unwrap();
    let (_, body) = raw.split_once("\r\n\r\n").unwrap();
    Reply {
        status: raw[9..12].parse().unwrap(),
        etag: None,
        body: body.to_owned(),
    }
}

async fn delete_area(hub: &Hub, c: &Circle) -> u64 {
    let body = format!(
        r#"{{"lat":{},"lon":{},"radius_m":{}}}"#,
        c.lat, c.lon, c.radius_m
    );
    send(hub, "POST", "/v1/points/delete-area", body.as_bytes(), true)
        .await
        .json::<DeletedReply>()
        .deleted
}

async fn delete_day(hub: &Hub, day: &str) -> u64 {
    send(hub, "DELETE", &format!("/v1/days/{day}"), b"", true)
        .await
        .json::<DeletedReply>()
        .deleted
}

async fn detail(hub: &Hub, day: &str) -> Vec<Point> {
    hub.get(&format!("/v1/days/{day}"))
        .await
        .json::<Detail>()
        .points
}

async fn tracks(hub: &Hub, day: &str, level: u8) -> Tracks {
    hub.get(&format!("/v1/tracks?period=day&at={day}&level={level}"))
        .await
        .json()
}

fn fixture<T: for<'de> Deserialize<'de>>(name: &str) -> T {
    axum::Json::<T>::from_bytes(history_fixture(name).as_bytes())
        .unwrap()
        .0
}

fn gap(p: &Point, c: &Circle) -> f64 {
    edge_circle_gap((p.lat, p.lon), (p.lat, p.lon), (c.lat, c.lon), c.radius_m)
}

fn deleted_key_count(conn: &Connection) -> i64 {
    conn.query_row("SELECT count(*) FROM deleted_keys", [], |r| r.get(0))
        .unwrap()
}

fn has_deleted_key(conn: &Connection, device: &str, p: &Point, source: &str) -> bool {
    conn.query_row(
        "SELECT count(*) FROM deleted_keys WHERE device_id = ?1 AND ts_ms = ?2 AND source = ?3",
        rusqlite::params![device, ts_ms(p), source],
        |r| r.get::<_, i64>(0),
    )
    .unwrap()
        == 1
}

/// Every value of every table, as text, for the "nothing about the circle is stored" check.
fn all_values(conn: &Connection) -> Vec<(String, rusqlite::types::Value)> {
    let tables: Vec<String> = conn
        .prepare("SELECT name FROM sqlite_master WHERE type = 'table'")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let mut out = Vec::new();
    for t in tables {
        let mut stmt = conn.prepare(&format!("SELECT * FROM \"{t}\"")).unwrap();
        let n = stmt.column_count();
        let mut rows = stmt.query([]).unwrap();
        while let Some(row) = rows.next().unwrap() {
            for i in 0..n {
                out.push((t.clone(), row.get(i).unwrap()));
            }
        }
    }
    out
}

fn assert_circle_not_stored(conn: &Connection, c: &Circle) {
    use rusqlite::types::Value;
    let texts = [c.lat.to_string(), c.lon.to_string()];
    for (table, v) in all_values(conn) {
        match v {
            Value::Real(x) => assert!(
                x != c.lat && x != c.lon && x != c.radius_m,
                "table {table} holds a circle value {x}"
            ),
            Value::Text(s) => assert!(
                !texts.iter().any(|t| s.contains(t.as_str())),
                "table {table} holds the circle's centre in {s:?}"
            ),
            _ => {}
        }
    }
}

#[tokio::test]
async fn delete_area_reproduces_the_hand_computed_fixture_day() {
    let hub = Hub::start("delete-fixture").await;
    let batch = history_fixture("overland-batch--zone-day.json");
    let reply = send(&hub, "POST", "/v1/ingest/overland", batch.as_bytes(), true).await;
    assert_eq!(reply.status, 200, "{}", reply.body);
    let before = detail(&hub, DAY).await;
    assert_eq!(before.len(), 53);

    let body = history_fixture("delete-area--detour-circle.json");
    let reply = send(
        &hub,
        "POST",
        "/v1/points/delete-area",
        body.as_bytes(),
        true,
    )
    .await;
    assert_eq!(reply.body, r#"{"deleted":2}"#);
    assert_eq!(
        reply.json::<DeletedReply>(),
        fixture::<DeletedReply>("deleted--detour-circle.json")
    );

    // Flags, totals and tracks exactly as the reference arithmetic computed them.
    assert_eq!(
        detail(&hub, DAY).await,
        fixture::<Detail>("day-detail--zone-day.json").points
    );
    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    let want: Days = fixture("days--zone-day.json");
    let (g, w) = (&days.days[0], &want.days[0]);
    assert_eq!(
        (&g.date, g.duration_s, g.point_count, g.max_speed_mps),
        (&w.date, w.duration_s, w.point_count, w.max_speed_mps)
    );
    assert!((g.distance_m - w.distance_m).abs() <= 0.1);
    for level in [0, 3] {
        let got = tracks(&hub, DAY, level).await;
        let want: Tracks = fixture(&format!("tracks--zone-day-level{level}.json"));
        assert_eq!(got, want, "level {level}");
    }

    // A retry from the phone's outbox deletes nothing more and changes nothing.
    let after = detail(&hub, DAY).await;
    let d: Circle = fixture("delete-area--detour-circle.json");
    assert_eq!(delete_area(&hub, &d).await, 0);
    assert_eq!(detail(&hub, DAY).await, after);
    assert_eq!(deleted_key_count(&hub.db()), 2);
}

/// Three sources on two days around a circle whose centre and radius match no stored value.
fn mixed_history(c: &Circle) -> Vec<(Point, &'static str)> {
    let mut out = Vec::new();
    // Phone, day 2026-06-14: east through the circle every 40 m and 20 s.
    for i in 0..=50 {
        let (lat, lon) = unproject(c.lat, c.lon, -1000.0 + f64::from(i) * 40.0, 7.0);
        out.push((
            phone_point(T0 - 3_600_000 + i64::from(i) * 20_000, lat, lon),
            "phone-1",
        ));
    }
    // Watch, same day: two points either side of the circle (the raw edge crosses it), then on.
    for (k, x) in [-400.0, 400.0, 800.0, 1200.0].into_iter().enumerate() {
        let (lat, lon) = unproject(c.lat, c.lon, x, -20.0);
        let mut p = phone_point(T0 + k as i64 * 60_000, lat, lon);
        p.source = "watch".into();
        out.push((p, "watch-1"));
    }
    // Health, next day 2026-06-15: north through the circle, then far away.
    for i in 0..=20 {
        let (lat, lon) = unproject(c.lat, c.lon, 30.0, -500.0 + f64::from(i) * 50.0);
        let mut p = phone_point(T0 + 86_400_000 + i64::from(i) * 30_000, lat, lon);
        p.source = "health".into();
        out.push((p, "phone-1"));
    }
    // Phone, 2026-06-15, 5 km east: far from the circle.
    for i in 0..10 {
        let (lat, lon) = unproject(c.lat, c.lon, 5000.0 + f64::from(i) * 50.0, 3.0);
        out.push((
            phone_point(
                T0 + 86_400_000 + 3_600_000 + i64::from(i) * 20_000,
                lat,
                lon,
            ),
            "phone-1",
        ));
    }
    out
}

fn odd_circle() -> Circle {
    let (lat, lon) = unproject(50.0, 10.0, 12_345.678, -3_210.987);
    Circle {
        lat,
        lon,
        radius_m: 123.456,
    }
}

#[tokio::test]
async fn delete_area_removes_inside_points_keeps_outside_ones_and_stores_no_circle() {
    let hub = Hub::start("delete-area").await;
    let c = odd_circle();
    let history = mixed_history(&c);
    let features: Vec<String> = history.iter().map(|(p, d)| feature(p, d)).collect();
    hub.ingest(&features).await;
    let days = ["2026-06-14", "2026-06-15"];
    let mut before = Vec::new();
    for d in days {
        before.push(detail(&hub, d).await);
    }
    let far_before = before[1]
        .iter()
        .filter(|p| p.source == "phone")
        .cloned()
        .collect::<Vec<_>>();
    let inside: Vec<&(Point, &str)> = history.iter().filter(|(p, _)| gap(p, &c) < 0.0).collect();
    assert!(inside.len() > 5);

    assert_eq!(delete_area(&hub, &c).await, inside.len() as u64);

    let conn = hub.db();
    // The deleted keys are recorded, and nothing else.
    assert_eq!(deleted_key_count(&conn), inside.len() as i64);
    for (p, device) in &inside {
        // Imports are keyed under `import` whatever install sent them (DEC-054).
        let device = if p.source == "health" {
            "import"
        } else {
            device
        };
        assert!(has_deleted_key(&conn, device, p, &p.source));
    }
    // No stored point lies inside; every outside point is still there with the same data, and
    // only break_before and keep may have changed (from false to true).
    let flagless = |p: &Point| {
        let mut p = p.clone();
        p.break_before = false;
        p.keep = false;
        p
    };
    for (d, old) in days.iter().zip(&before) {
        let now = detail(&hub, d).await;
        assert!(now.iter().all(|p| gap(p, &c) >= 0.0), "{d}: a point inside");
        let kept: Vec<&Point> = old.iter().filter(|p| gap(p, &c) >= 0.0).collect();
        assert_eq!(now.len(), kept.len(), "{d}");
        for (n, o) in now.iter().zip(&kept) {
            assert_eq!(flagless(n), flagless(o));
            assert!(n.break_before >= o.break_before && n.keep >= o.keep);
            if n.keep && !o.keep {
                assert!(gap(n, &c) <= KEEP_MARGIN_M + 50.0 || n.source == "watch");
            }
        }
    }
    // The first phone point after the removed run breaks; the watch edge across the circle
    // breaks although no watch point was inside; both ends of that edge are keep.
    let day1 = detail(&hub, "2026-06-14").await;
    let phone: Vec<&Point> = day1.iter().filter(|p| p.source == "phone").collect();
    let first_after = phone.iter().position(|p| gap(p, &c) > 0.0 && p.lon > c.lon);
    let first_after = phone[first_after.unwrap()];
    assert!(first_after.break_before && first_after.keep);
    assert_eq!(phone.iter().filter(|p| p.break_before).count(), 1);
    let watch: Vec<&Point> = day1.iter().filter(|p| p.source == "watch").collect();
    assert_eq!(watch.len(), 4);
    assert_eq!(
        watch.iter().map(|p| p.break_before).collect::<Vec<_>>(),
        [false, true, false, false]
    );
    assert_eq!(
        watch.iter().map(|p| p.keep).collect::<Vec<_>>(),
        [true, true, false, false]
    );
    // The far points are untouched, flags included.
    let far_now: Vec<Point> = detail(&hub, "2026-06-15")
        .await
        .into_iter()
        .filter(|p| p.source == "phone")
        .collect();
    assert_eq!(far_now, far_before);
    // No table holds the circle.
    assert_circle_not_stored(&conn, &c);
}

#[tokio::test]
async fn delete_area_refuses_radii_outside_10_to_5000_m_and_bad_bodies() {
    let hub = Hub::start("delete-radius").await;
    let p = phone_point(T0, 50.0, 10.0);
    hub.ingest(&[feature(&p, "phone-1")]).await;
    let invalid =
        |name: &str| std::fs::read(repo_root().join("fixtures/hub/invalid").join(name)).unwrap();
    for (name, code) in [
        ("delete-area--radius-below-10.json", "invalid_radius"),
        ("delete-area--radius-above-5000.json", "invalid_radius"),
        ("delete-area--missing-radius.json", "invalid_body"),
    ] {
        let reply = send(&hub, "POST", "/v1/points/delete-area", &invalid(name), true).await;
        reply.assert_error(400, code);
    }
    let reply = send(
        &hub,
        "POST",
        "/v1/points/delete-area",
        br#"{"lat":50.0,"lon":10.0,"radius_m":5000.5}"#,
        true,
    )
    .await;
    assert_eq!(reply.status, 400);
    let want = std::fs::read(repo_root().join("fixtures/hub/valid/error--invalid-radius.json"));
    let want = axum::Json::<ErrorReply>::from_bytes(&want.unwrap())
        .unwrap()
        .0;
    assert_eq!(
        axum::Json::<ErrorReply>::from_bytes(reply.body.as_bytes())
            .unwrap()
            .0,
        want
    );
    for body in [
        &br#"{"lat":50.0,"lon":10.0,"radius_m":100,"label":"home"}"#[..],
        br#"{"lat":95.0,"lon":10.0,"radius_m":100}"#,
        br#"not json"#,
    ] {
        send(&hub, "POST", "/v1/points/delete-area", body, true)
            .await
            .assert_error(400, "invalid_body");
    }
    // Without a bearer (no body: the hub answers before reading one).
    send(&hub, "POST", "/v1/points/delete-area", b"", false)
        .await
        .assert_error(401, "unauthorized");
    // Nothing was deleted by a refused request.
    assert_eq!(detail(&hub, DAY).await.len(), 1);
    assert_eq!(deleted_key_count(&hub.db()), 0);
    // Both limits are accepted: 10 m removes the point at the centre, 5000 m finds nothing more.
    for (r, n) in [(10.0, 1), (5000.0, 0)] {
        let c = Circle {
            lat: 50.0,
            lon: 10.0,
            radius_m: r,
        };
        assert_eq!(delete_area(&hub, &c).await, n);
    }
}

#[tokio::test]
async fn delete_day_removes_only_that_local_day() {
    let hub = Hub::start("delete-day").await;
    // T0 is 2026-06-14T11:00:00Z; local day 2026-06-14 at +01:00 is 06-13T23:00Z..06-14T23:00Z.
    let midnight = T0 - 12 * 3_600_000; // 2026-06-13T23:00:00Z
    let run = |start: i64, n: i64, offset: i32, lon0: f64| -> Vec<Point> {
        (0..n)
            .map(|i| {
                let mut p = phone_point(start + i * 20_000, 50.0, lon0 + i as f64 * 0.001);
                p.utc_offset_min = offset;
                p
            })
            .collect()
    };
    let day13 = run(midnight - 30 * 60_000, 5, 60, 10.0); // 22:30Z: local 06-13 23:30
    let early14 = run(midnight + 10 * 60_000, 5, 60, 10.1); // 23:10Z: local 06-14 00:10
    let late14 = run(midnight + 23 * 3_600_000 - 20 * 60_000, 5, 60, 10.2); // 21:40Z: local 22:40
    let day15 = run(midnight + 24 * 3_600_000 + 10 * 60_000, 5, 60, 10.3); // local 06-15 00:10
    // UTC 06-15T03:00Z at -05:00 is local 06-14 22:00: day 2026-06-14 too.
    let west14 = run(midnight + 28 * 3_600_000, 3, -300, 10.4);
    let mut health = run(midnight + 3_600_000, 3, 60, 10.5);
    for p in &mut health {
        p.source = "health".into();
    }
    let mut features = Vec::new();
    for set in [&day13, &early14, &late14, &day15, &west14, &health] {
        features.extend(set.iter().map(|p| feature(p, "phone-1")));
    }
    hub.ingest(&features).await;
    let d13 = detail(&hub, "2026-06-13").await;
    assert_eq!(d13.len(), 5);
    assert_eq!(detail(&hub, "2026-06-14").await.len(), 16);
    let d15_before = detail(&hub, "2026-06-15").await;
    assert_eq!(d15_before.len(), 5);
    let lines13 = tracks(&hub, "2026-06-13", 0).await;
    // Listing the days stores their summaries; the deleted day's must go with its points (F-091).
    hub.get("/v1/days?from=2026-06-01&to=2026-06-30").await;
    let summaries = || -> i64 {
        hub.db()
            .query_row(
                "SELECT count(*) FROM day_summary WHERE day = '2026-06-14'",
                [],
                |row| row.get(0),
            )
            .unwrap()
    };
    assert_eq!(summaries(), 1);

    assert_eq!(delete_day(&hub, "2026-06-14").await, 16);
    assert_eq!(summaries(), 0);

    assert!(detail(&hub, "2026-06-14").await.is_empty());
    assert!(tracks(&hub, "2026-06-14", 0).await.features.is_empty());
    assert_eq!(detail(&hub, "2026-06-13").await, d13);
    assert_eq!(tracks(&hub, "2026-06-13", 0).await, lines13);
    // The first remaining phone point after the deleted run breaks; nothing else changes.
    let d15 = detail(&hub, "2026-06-15").await;
    assert_eq!(d15.len(), 5);
    assert!(d15[0].break_before);
    for (n, o) in d15.iter().zip(&d15_before).skip(1) {
        assert_eq!(n, o);
    }
    let days: Days = hub
        .get("/v1/days?from=2026-06-01&to=2026-06-30")
        .await
        .json();
    let listed: Vec<&str> = days.days.iter().map(|d| d.date.as_str()).collect();
    assert_eq!(listed, ["2026-06-13", "2026-06-15"]);
    let conn = hub.db();
    assert_eq!(deleted_key_count(&conn), 16);
    for p in early14.iter().chain(&late14).chain(&west14) {
        assert!(has_deleted_key(&conn, "phone-1", p, "phone"));
    }
    for p in &health {
        assert!(has_deleted_key(&conn, "import", p, "health"));
    }
    // A retry and an empty day delete nothing; malformed dates are refused.
    assert_eq!(delete_day(&hub, "2026-06-14").await, 0);
    assert_eq!(delete_day(&hub, "2020-01-01").await, 0);
    for bad in ["2026-02-30", "today", "2026-6-14"] {
        send(&hub, "DELETE", &format!("/v1/days/{bad}"), b"", true)
            .await
            .assert_error(400, "invalid_query");
    }
    send(&hub, "DELETE", "/v1/days/2026-06-13", b"", false)
        .await
        .assert_error(401, "unauthorized");
    assert_eq!(detail(&hub, "2026-06-13").await.len(), 5);
}

/// Whether the database and its log hold `needle`. The database must be readable and only the log
/// may be absent, so a file that cannot be read never passes for a clean one.
/// `deletion_traces.rs` has the same rule.
fn carvable(
    database: &Path,
    needle: &[u8],
    read: impl Fn(&Path) -> io::Result<Vec<u8>>,
) -> io::Result<(bool, bool)> {
    let holds = |bytes: Vec<u8>| bytes.windows(needle.len()).any(|w| w == needle);
    let in_database = holds(read(database)?);
    let mut wal = database.as_os_str().to_owned();
    wal.push("-wal");
    let in_wal = match read(Path::new(&wal)) {
        Ok(bytes) => holds(bytes),
        Err(e) if e.kind() == io::ErrorKind::NotFound => false,
        Err(e) => return Err(e),
    };
    Ok((in_database, in_wal))
}

#[test]
fn only_an_absent_log_reads_as_clean() {
    let database = Path::new("hub.sqlite");
    let failing = |log: bool, kind: io::ErrorKind| {
        carvable(database, b"x", move |path| {
            if path.to_string_lossy().ends_with("-wal") == log {
                Err(kind.into())
            } else {
                Ok(Vec::new())
            }
        })
    };
    assert!(failing(false, io::ErrorKind::NotFound).is_err());
    assert!(failing(false, io::ErrorKind::PermissionDenied).is_err());
    assert!(failing(true, io::ErrorKind::PermissionDenied).is_err());
    assert_eq!(
        failing(true, io::ErrorKind::NotFound).unwrap(),
        (false, false)
    );
}

/// S1: a deletion leaves no frame of the deleted point in the write-ahead log, even while the hub
/// (and a reader) keep the database open, and none in the database file.
#[tokio::test]
async fn delete_area_leaves_no_deleted_coordinates_in_the_wal() {
    let hub = Hub::start("delete-wal").await;
    let p = phone_point(T0, 50.123_456_789, 10.0);
    hub.ingest(&[feature(&p, "phone-1")]).await;
    let reader = hub.db();
    let lat: f64 = reader
        .query_row("SELECT lat FROM points", [], |r| r.get(0))
        .unwrap();
    let needle = lat.to_be_bytes();
    let database = hub.dir.join("hub.sqlite");
    let read = |path: &Path| std::fs::read(path);
    let (in_database, in_wal) = carvable(&database, &needle, read).unwrap();
    assert!(in_database || in_wal, "fixture must hold the point");
    let c = Circle {
        lat,
        lon: 10.0,
        radius_m: 10.0,
    };
    assert_eq!(delete_area(&hub, &c).await, 1);
    let (in_database, in_wal) = carvable(&database, &needle, read).unwrap();
    assert!(!in_wal, "the deleted point is still in the WAL");
    assert!(!in_database, "the deleted point is still in the database");
    drop(reader);
}

/// Ten phone points 20 s apart inside one circle on one local day, ingested.
async fn cutoff_fixture(hub: &Hub) -> Vec<Point> {
    let points: Vec<Point> = (0..10)
        .map(|i| phone_point(T0 + i * 20_000, 50.0, 10.0 + i as f64 * 0.0001))
        .collect();
    let features: Vec<String> = points.iter().map(|p| feature(p, "phone-1")).collect();
    hub.ingest(&features).await;
    points
}

/// Issue #216: a re-sent day deletion carries `before_ms`, so points recorded after the original
/// deletion survive; the first kept point breaks, and requests without it still remove the day.
#[tokio::test]
async fn delete_day_with_a_cutoff_keeps_later_points_and_breaks_the_first() {
    let hub = Hub::start("delete-day-cutoff").await;
    let points = cutoff_fixture(&hub).await;
    let day = DAY;
    assert_eq!(detail(&hub, day).await.len(), 10);

    let body = format!(r#"{{"before_ms":{}}}"#, ts_ms(&points[5]));
    let reply = send(
        &hub,
        "DELETE",
        &format!("/v1/days/{day}"),
        body.as_bytes(),
        true,
    )
    .await;
    assert_eq!(reply.json::<DeletedReply>().deleted, 5);

    let left = detail(&hub, day).await;
    assert_eq!(left.len(), 5);
    assert!(
        left[0].break_before,
        "the first kept point follows a removed run"
    );
    assert!(left[1..].iter().all(|p| !p.break_before));
    let conn = hub.db();
    assert_eq!(deleted_key_count(&conn), 5);
    assert!(has_deleted_key(&conn, "phone-1", &points[4], "phone"));
    assert!(!has_deleted_key(&conn, "phone-1", &points[5], "phone"));
    drop(conn);

    // The same cutoff again removes nothing; an empty body then removes the rest, as before.
    let again = send(
        &hub,
        "DELETE",
        &format!("/v1/days/{day}"),
        body.as_bytes(),
        true,
    )
    .await;
    assert_eq!(again.json::<DeletedReply>().deleted, 0);
    assert_eq!(delete_day(&hub, day).await, 5);
    assert!(detail(&hub, day).await.is_empty());
}

#[tokio::test]
async fn delete_area_with_a_cutoff_keeps_later_points_and_breaks_the_first() {
    let hub = Hub::start("delete-area-cutoff").await;
    let points = cutoff_fixture(&hub).await;
    let body = format!(
        r#"{{"lat":50.0,"lon":10.0,"radius_m":500,"before_ms":{}}}"#,
        ts_ms(&points[5])
    );
    let reply = send(
        &hub,
        "POST",
        "/v1/points/delete-area",
        body.as_bytes(),
        true,
    )
    .await;
    assert_eq!(reply.json::<DeletedReply>().deleted, 5);
    let left = detail(&hub, DAY).await;
    assert_eq!(left.len(), 5);
    assert!(left[0].break_before);
    // The later points sit inside the circle too, but the deletion was made before they were
    // recorded: their edges stay, so the route keeps its line.
    assert!(left[1..].iter().all(|p| !p.break_before));
    assert!(left.iter().all(|p| !p.keep));
    let drawn = tracks(&hub, DAY, 0).await;
    assert_eq!(drawn.features[0].geometry.coordinates.len(), 1);
    assert_eq!(deleted_key_count(&hub.db()), 5);

    // Without it every point inside goes, as before.
    let plain = Circle {
        lat: 50.0,
        lon: 10.0,
        radius_m: 500.0,
    };
    assert_eq!(delete_area(&hub, &plain).await, 5);
}

#[tokio::test]
async fn a_cutoff_that_is_not_an_integer_or_has_company_is_refused() {
    let hub = Hub::start("delete-cutoff-body").await;
    cutoff_fixture(&hub).await;
    for body in [
        r#"{"before_ms":1.5}"#,
        r#"{"before_ms":"1781434900000"}"#,
        r#"{"before_ms":null,"extra":1}"#,
        r#"{"extra":1}"#,
    ] {
        send(
            &hub,
            "DELETE",
            &format!("/v1/days/{DAY}"),
            body.as_bytes(),
            true,
        )
        .await
        .assert_error(400, "invalid_body");
    }
    for body in [
        r#"{"lat":50.0,"lon":10.0,"radius_m":500,"before_ms":1.5}"#,
        r#"{"lat":50.0,"lon":10.0,"radius_m":500,"before_ms":"x"}"#,
    ] {
        send(
            &hub,
            "POST",
            "/v1/points/delete-area",
            body.as_bytes(),
            true,
        )
        .await
        .assert_error(400, "invalid_body");
    }
    // The contract's fixtures: the invalid ones are refused, the valid one is accepted (its cutoff is
    // 100 s after the first point, so five go).
    let fixture_bytes = |kind: &str, name: &str| {
        std::fs::read(repo_root().join("fixtures/hub").join(kind).join(name)).unwrap()
    };
    for name in [
        "delete-day--negative-cutoff.json",
        "delete-day--unknown-member.json",
    ] {
        let body = fixture_bytes("invalid", name);
        send(&hub, "DELETE", &format!("/v1/days/{DAY}"), &body, true)
            .await
            .assert_error(400, "invalid_body");
    }
    let body = fixture_bytes("invalid", "delete-area--fractional-cutoff.json");
    send(&hub, "POST", "/v1/points/delete-area", &body, true)
        .await
        .assert_error(400, "invalid_body");
    assert_eq!(detail(&hub, DAY).await.len(), 10);
    let body = fixture_bytes("valid", "delete-day--cutoff.json");
    let reply = send(&hub, "DELETE", &format!("/v1/days/{DAY}"), &body, true).await;
    assert_eq!(reply.json::<DeletedReply>().deleted, 5);
}
