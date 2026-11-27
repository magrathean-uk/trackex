//! DEC-054: imported points (`health`, `gpx`, `timeline`) are stored and keyed under the literal
//! `device_id` `import`, whatever install sent them, and migration 4 re-keys the imports already
//! stored under an install id. The conformance replay (`overland_conformance.rs`) covers the rest
//! of interface 2 with this rule in force.

#[path = "support/synth.rs"]
mod synth;

use std::sync::atomic::{AtomicUsize, Ordering};

use hub::api::ingest::{BatchCounts, parse_batch, store_batch_counts};
use hub::store::points::{IMPORT_DEVICE_ID, NewPoint, Source};
use hub::store::{Store, migrations};
use rusqlite::{Connection, params};
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const UUID_A: &str = "0E3B6F8A-1C2D-4E5F-8A9B-0C1D2E3F4A5B";
const UUID_B: &str = "7A6B5C4D-3E2F-4A1B-9C8D-7E6F5A4B3C2D";
const UUID_C: &str = "C0FFEE00-1111-4222-8333-444455556666";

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

fn features(points: &[Point], device_id: &str) -> Vec<String> {
    points.iter().map(|p| feature(p, device_id)).collect()
}

fn body(features: &[String]) -> String {
    format!(r#"{{"locations":[{}]}}"#, features.join(","))
}

fn device_ids(conn: &Connection, source: &str) -> Vec<(String, i64)> {
    let mut stmt = conn
        .prepare(
            "SELECT device_id, count(*) FROM points WHERE source = ?1
             GROUP BY device_id ORDER BY device_id",
        )
        .unwrap();
    stmt.query_map([source], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

/// `DELETE /v1/days/{day}` with the hub's bearer; returns status and body.
async fn delete_day(hub: &Hub, day: &str) -> (u16, String) {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "DELETE /v1/days/{day} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: 0\r\nAuthorization: Bearer {}\r\n\r\n",
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let raw = String::from_utf8(raw).unwrap();
    let body = raw.split_once("\r\n\r\n").unwrap().1.to_owned();
    (raw[9..12].parse().unwrap(), body)
}

#[test]
fn import_sources_are_the_only_ones_rekeyed() {
    assert_eq!(IMPORT_DEVICE_ID, "import");
    for s in [Source::Health, Source::Gpx, Source::Timeline] {
        assert!(s.is_import(), "{s:?}");
    }
    for s in [Source::Phone, Source::Watch, Source::Overland] {
        assert!(!s.is_import(), "{s:?}");
    }
    let mixed: Vec<Point> = ["phone", "watch", "health", "gpx", "timeline", "overland"]
        .iter()
        .enumerate()
        .flat_map(|(i, s)| track(s, T0 + i as i64 * 600_000, 1))
        .collect();
    let parsed =
        parse_batch(body(&features(&mixed, UUID_A)).as_bytes()).unwrap_or_else(|e| panic!("{e:?}"));
    let ids: Vec<(&str, &str)> = parsed
        .iter()
        .map(|p| (p.source.as_str(), p.device_id.as_str()))
        .collect();
    assert_eq!(
        ids,
        [
            ("phone", UUID_A),
            ("watch", UUID_A),
            ("health", "import"),
            ("gpx", "import"),
            ("timeline", "import"),
            ("overland", UUID_A),
        ]
    );
}

/// (a) A health point sent under install A and again under install B is stored once, under
/// `import`; the same holds for gpx and timeline.
#[tokio::test]
async fn import_points_from_two_installs_are_stored_once() {
    let hub = Hub::start("import-two-installs").await;
    let mut points = track("health", T0, 20);
    points.extend(track("gpx", T0 + 3_600_000, 10));
    points.extend(track("timeline", T0 + 7_200_000, 5));
    hub.ingest(&features(&points, UUID_A)).await;
    hub.ingest(&features(&points, UUID_B)).await;
    let conn = hub.db();
    assert_eq!(device_ids(&conn, "health"), [("import".to_owned(), 20)]);
    assert_eq!(device_ids(&conn, "gpx"), [("import".to_owned(), 10)]);
    assert_eq!(device_ids(&conn, "timeline"), [("import".to_owned(), 5)]);
    let detail: Detail = hub.get("/v1/days/2026-06-14").await.json();
    assert_eq!(detail.points.len(), 35);
}

/// (b) After a day is deleted, the same health batch replayed under a new install adds nothing:
/// every point is dropped as deleted.
#[tokio::test]
async fn deleted_import_day_stays_deleted_after_a_reinstall() {
    let hub = Hub::start("import-reinstall").await;
    let points = track("health", T0, 30);
    hub.ingest(&features(&points, UUID_A)).await;
    let (status, reply) = delete_day(&hub, "2026-06-14").await;
    assert_eq!((status, reply.as_str()), (200, r#"{"deleted":30}"#));

    let replay = body(&features(&points, UUID_C));
    let batch = parse_batch(replay.as_bytes()).unwrap_or_else(|e| panic!("{e:?}"));
    let counts = store_batch_counts(&mut hub.db(), &batch).unwrap();
    assert_eq!(
        counts,
        BatchCounts {
            added: 0,
            dropped_deleted: 30
        }
    );
    // The HTTP path agrees and the day stays empty.
    hub.ingest(&features(&points, UUID_B)).await;
    let detail: Detail = hub.get("/v1/days/2026-06-14").await.json();
    assert!(detail.points.is_empty());
    let conn = hub.db();
    let keys: i64 = conn
        .query_row(
            "SELECT count(*) FROM deleted_keys WHERE device_id = 'import' AND source = 'health'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(keys, 30);
}

/// (c) Live phone and watch points keep their install id: two installs stay separate.
#[tokio::test]
async fn live_points_from_two_installs_stay_separate() {
    let hub = Hub::start("import-live-separate").await;
    for source in ["phone", "watch"] {
        let points = track(source, T0, 10);
        hub.ingest(&features(&points, UUID_A)).await;
        hub.ingest(&features(&points, UUID_B)).await;
    }
    let conn = hub.db();
    for source in ["phone", "watch"] {
        assert_eq!(
            device_ids(&conn, source),
            [(UUID_A.to_owned(), 10), (UUID_B.to_owned(), 10)],
            "{source}"
        );
    }
}

// ------------------------------------------------------------------ migration 4

/// A database file under the routed temporary directory, removed with its WAL files on drop.
struct TempDb(std::path::PathBuf);

impl TempDb {
    fn new(tag: &str) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = format!("trackex-import-{tag}-{}-{n}.sqlite", std::process::id());
        let db = Self(std::env::temp_dir().join(name));
        db.remove();
        db
    }

    fn remove(&self) {
        for suffix in ["", "-wal", "-shm"] {
            let mut path = self.0.clone().into_os_string();
            path.push(suffix);
            let _ = std::fs::remove_file(path);
        }
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        self.remove();
    }
}

/// 2026-06-14T09:00:00Z; every seeded point is at +01:00.
const D14: i64 = 1_781_427_600_000;
const DAY_MS: i64 = 86_400_000;

fn seed(device_id: &str, ts_ms: i64, source: Source, break_before: bool) -> NewPoint {
    NewPoint {
        device_id: device_id.to_owned(),
        ts_ms,
        utc_offset_min: 60,
        lat: 50.0,
        lon: 10.0 + (ts_ms % 1_000_000) as f64 * 1e-9,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 1.0,
        course: -1.0,
        source,
        event: None,
        synthetic: false,
        break_before,
        keep: false,
        import_run: None,
    }
}

/// Seeds a row into a database at schema version 3, which has no `import_run` column yet.
fn add(conn: &Connection, p: &NewPoint) -> i64 {
    conn.execute(
        "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
             horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
        rusqlite::params![
            p.device_id,
            p.ts_ms,
            p.utc_offset_min,
            hub::store::points::day_key(p.ts_ms, p.utc_offset_min),
            p.lat,
            p.lon,
            p.altitude,
            p.horizontal_accuracy,
            p.speed,
            p.course,
            p.source.as_str(),
            p.event.map(|e| e.as_str()),
            p.synthetic,
            p.break_before,
            p.keep,
        ],
    )
    .unwrap();
    conn.last_insert_rowid()
}

/// Every row of `table`, as text, in a stable order.
fn dump(conn: &Connection, table: &str, order: &str) -> Vec<String> {
    let mut stmt = conn
        .prepare(&format!("SELECT * FROM {table} ORDER BY {order}"))
        .unwrap();
    let n = stmt.column_count();
    stmt.query_map([], |r| {
        let mut row = Vec::with_capacity(n);
        for i in 0..n {
            row.push(format!("{:?}", r.get::<_, rusqlite::types::Value>(i)?));
        }
        Ok(row.join("|"))
    })
    .unwrap()
    .map(Result::unwrap)
    .collect()
}

fn ids(conn: &Connection, sql: &str) -> Vec<i64> {
    let mut stmt = conn.prepare(sql).unwrap();
    stmt.query_map([], |r| r.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn scalar(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(sql, [], |r| r.get(0)).unwrap()
}

#[test]
fn migration_4_rekeys_stored_imports() {
    let db = TempDb::new("migrate-4");
    let mut originals = Vec::new();
    let phone_before;
    {
        let conn = Connection::open(&db.0).unwrap();
        for (i, sql) in migrations::MIGRATIONS[..3].iter().enumerate() {
            conn.execute_batch(sql).unwrap();
            conn.pragma_update(None, "user_version", i as i64 + 1)
                .unwrap();
        }
        assert_eq!(migrations::version(&conn).unwrap(), 3);
        // Day 14: health originals under A (one with a break set by an earlier delete-area), a gpx
        // fix already under `import`, phone points under A and B at the same times.
        for k in 0..5 {
            let t = D14 + k * 20_000;
            originals.push(add(&conn, &seed(UUID_A, t, Source::Health, k == 2)));
        }
        let gpx = add(&conn, &seed("import", D14 + 600_000, Source::Gpx, false));
        originals.push(gpx);
        for k in 0..3 {
            let t = D14 + 1_200_000 + k * 20_000;
            add(&conn, &seed(UUID_A, t, Source::Phone, false));
            add(&conn, &seed(UUID_B, t, Source::Phone, false));
        }
        // Day 15: health deleted under A (keys only), then resurrected under B.
        for k in 0..4 {
            conn.execute(
                "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, 'health')",
                params![UUID_A, D14 + DAY_MS + k * 20_000],
            )
            .unwrap();
        }
        // A deleted phone key under A stays as it is.
        conn.execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, 'phone')",
            params![UUID_A, D14 + DAY_MS + 900_000],
        )
        .unwrap();
        for k in 0..4 {
            add(
                &conn,
                &seed(UUID_B, D14 + DAY_MS + k * 20_000, Source::Health, false),
            );
        }
        // Resurrected copies of the day 14 imports under B (later ids), including the gpx fix.
        for k in 0..5 {
            add(
                &conn,
                &seed(UUID_B, D14 + k * 20_000, Source::Health, false),
            );
        }
        add(&conn, &seed(UUID_B, D14 + 600_000, Source::Gpx, false));
        // Day 16: phone only, never touched; its geometry stays.
        for k in 0..3 {
            add(
                &conn,
                &seed(UUID_A, D14 + 2 * DAY_MS + k * 20_000, Source::Phone, false),
            );
        }
        for day in ["2026-06-14", "2026-06-15", "2026-06-16"] {
            for level in 0..=3 {
                conn.execute(
                    "INSERT INTO day_geometry (day, level, geojson, vertex_count)
                     VALUES (?1, ?2, '{}', 0)",
                    params![day, level],
                )
                .unwrap();
            }
        }
        // Migration 5 later appends the `import_run` column, NULL for these rows.
        phone_before = dump(&conn, "points WHERE source = 'phone'", "id")
            .into_iter()
            .map(|row| format!("{row}|Null"))
            .collect::<Vec<_>>();
    }

    // Migration 4 alone clears the cached geometry of the affected days only.
    {
        let conn = Connection::open(&db.0).unwrap();
        conn.execute_batch(migrations::MIGRATIONS[3]).unwrap();
        conn.pragma_update(None, "user_version", 4).unwrap();
        assert_eq!(
            dump(&conn, "(SELECT DISTINCT day FROM day_geometry)", "day"),
            ["Text(\"2026-06-16\")"]
        );
    }

    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert_eq!(migrations::version(conn).unwrap(), migrations::LATEST);

    // One row per (ts, source) for imports, all under `import`, and they are the first writes.
    assert_eq!(
        scalar(
            conn,
            "SELECT count(*) FROM (SELECT 1 FROM points WHERE source IN ('health','gpx','timeline')
             GROUP BY ts_ms, source HAVING count(*) > 1)"
        ),
        0
    );
    assert_eq!(
        scalar(
            conn,
            "SELECT count(*) FROM points
             WHERE source IN ('health','gpx','timeline') AND device_id <> 'import'"
        ),
        0
    );
    let kept = ids(
        conn,
        "SELECT id FROM points WHERE source IN ('health','gpx','timeline') ORDER BY id",
    );
    assert_eq!(kept, originals);
    // The flag delete-area set on an original is still there.
    assert_eq!(
        scalar(
            conn,
            &format!(
                "SELECT break_before FROM points WHERE source = 'health' AND ts_ms = {}",
                D14 + 40_000
            )
        ),
        1
    );
    // The resurrected deleted day is gone.
    assert_eq!(
        scalar(conn, "SELECT count(*) FROM points WHERE day = '2026-06-15'"),
        0
    );
    // Deleted keys are re-keyed, with no install-keyed import rows left; the phone key stays.
    assert_eq!(
        dump(conn, "deleted_keys", "device_id, ts_ms, source"),
        [format!(
            "Text(\"{UUID_A}\")|Integer({})|Text(\"phone\")",
            D14 + DAY_MS + 900_000
        )]
        .into_iter()
        .chain((0..4).map(|k| format!(
            "Text(\"import\")|Integer({})|Text(\"health\")",
            D14 + DAY_MS + k * 20_000
        )))
        .collect::<Vec<_>>()
    );
    // Phone rows are untouched.
    assert_eq!(
        dump(conn, "points WHERE source = 'phone'", "id"),
        phone_before
    );
    // day_index counts equal the points per day.
    assert_eq!(
        dump(
            conn,
            "(SELECT day, point_count FROM day_index WHERE point_count > 0)",
            "day"
        ),
        dump(
            conn,
            "(SELECT day, count(*) AS n FROM points GROUP BY day)",
            "day"
        )
    );
    // Migration 5 then clears every cached geometry once (DEC-060).
    assert!(dump(conn, "(SELECT DISTINCT day FROM day_geometry)", "day").is_empty());

    // Re-running the migration changes nothing.
    let tables = [
        ("points", "id"),
        ("deleted_keys", "device_id, ts_ms, source"),
        ("day_index", "day"),
        ("day_geometry", "day, level"),
    ];
    let before: Vec<Vec<String>> = tables.iter().map(|(t, o)| dump(conn, t, o)).collect();
    conn.execute_batch(migrations::MIGRATIONS[3]).unwrap();
    let after: Vec<Vec<String>> = tables.iter().map(|(t, o)| dump(conn, t, o)).collect();
    assert_eq!(before, after);
}

/// A database at schema version 3 (migrations 1 to 3 only).
fn open_v3(db: &TempDb) -> Connection {
    let conn = Connection::open(&db.0).unwrap();
    for (i, sql) in migrations::MIGRATIONS[..3].iter().enumerate() {
        conn.execute_batch(sql).unwrap();
        conn.pragma_update(None, "user_version", i as i64 + 1)
            .unwrap();
    }
    conn
}

/// The reviewer's sequence: a health track under B, its first point after a deleted area
/// replayed under A (which sorts before B), then the area deleted. Delete-area sets
/// `break_before` on the A copy only, as it comes first in the source sequence. Migration 4 keeps
/// the B row (the first write) and must carry the break over, so no line joins across the area.
#[test]
fn migration_4_keeps_a_break_from_any_copy() {
    let db = TempDb::new("migrate-4-break");
    let t = |k: i64| D14 + k * 20_000;
    let original;
    {
        let conn = open_v3(&db);
        let b: Vec<i64> = [0, 1, 3, 4]
            .into_iter()
            .map(|k| add(&conn, &seed(UUID_B, t(k), Source::Health, false)))
            .collect();
        original = b[2];
        add(&conn, &seed(UUID_A, t(3), Source::Health, true));
        conn.execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, 'health')",
            params![UUID_B, t(2)],
        )
        .unwrap();
    }
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert_eq!(
        ids(
            conn,
            &format!(
                "SELECT id FROM points WHERE source = 'health' AND ts_ms = {}",
                t(3)
            )
        ),
        [original]
    );
    // t0, t1, t3 (with the break), t4.
    let flags: String = conn
        .query_row(
            "SELECT group_concat(break_before, '') FROM
             (SELECT break_before FROM points WHERE source = 'health' ORDER BY ts_ms)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(flags, "0010");
}

/// A health point of `device_id` at `t` (seed offset +01:00), `x`, `y` metres from (50, 10).
fn seed_at(device_id: &str, t: i64, (x, y): (f64, f64), keep: bool) -> NewPoint {
    let (lat, lon) = unproject(50.0, 10.0, x, y);
    NewPoint {
        lat,
        lon,
        keep,
        ..seed(device_id, t, Source::Health, false)
    }
}

/// Every level-3 chord of `day` stays out of a circle of `radius` m at (50, 10).
fn assert_level3_clear(conn: &Connection, day: &str, radius: f64) -> usize {
    let (lines, _) = hub::geo::day::cached_lines(conn, day, 3).unwrap();
    let mut vertices = 0;
    for line in &lines {
        vertices += line.coordinates.len();
        for w in line.coordinates.windows(2) {
            let gap = hub::geo::edge_circle_gap(
                (w[0][1], w[0][0]),
                (w[1][1], w[1][0]),
                (50.0, 10.0),
                radius,
            );
            assert!(gap > -RIM_TOLERANCE_M, "level 3 enters by {gap} m");
        }
    }
    vertices
}

/// Issue #123: two install copies of a health fix at a bend beside a deleted circle (100 m at
/// (50, 10)). The purge marked only the A copy `keep` (its edge from the previous fix comes within
/// the margin; the B copy's edges do not). Migration 4 keeps the B row, the first write, and must
/// carry the flag over: without it level 3 drops the bend and the chord crosses the circle.
#[test]
fn migration_4_keeps_a_keep_flag_from_any_copy() {
    let db = TempDb::new("migrate-4-keep");
    let t = |k: i64| D14 + k * 20_000;
    let (first, payload);
    {
        let conn = open_v3(&db);
        add(&conn, &seed_at(UUID_B, t(0), (-400.0, -90.0), true));
        let b = seed_at(UUID_B, t(1), (300.0, -140.0), false);
        first = add(&conn, &b);
        payload = (b.lat, b.lon);
        add(&conn, &seed_at(UUID_B, t(2), (400.0, -90.0), false));
        add(&conn, &seed_at(UUID_A, t(1), (300.0, -140.0), true));
    }
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    let row: (i64, f64, f64, bool, bool) = conn
        .query_row(
            "SELECT id, lat, lon, break_before, keep FROM points WHERE ts_ms = ?1",
            params![t(1)],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    assert_eq!(row, (first, payload.0, payload.1, false, true));
    assert_eq!(assert_level3_clear(conn, "2026-06-14", 100.0), 3);
}

/// Copies of one key at different positions: the kept copy's edges were never checked against
/// a purged circle, so the line breaks before it and before the next fix of its source on each
/// local day (here one at +01:00 and one at -10:00, a day earlier).
#[test]
fn migration_4_breaks_round_copies_that_disagree_on_position() {
    let db = TempDb::new("migrate-4-moved");
    let t = |k: i64| D14 + k * 20_000;
    {
        let conn = open_v3(&db);
        add(&conn, &seed_at(UUID_B, t(0), (-400.0, 0.0), false));
        add(&conn, &seed_at(UUID_B, t(1), (0.0, 300.0), false));
        add(&conn, &seed_at(UUID_A, t(1), (0.0, -300.0), false));
        let mut other_day = seed_at(UUID_B, t(2), (0.0, 900.0), false);
        other_day.utc_offset_min = -600;
        add(&conn, &other_day);
        add(&conn, &seed_at(UUID_B, t(3), (400.0, 0.0), false));
        add(&conn, &seed_at(UUID_B, t(4), (500.0, 0.0), false));
    }
    let store = Store::open(&db.0).unwrap();
    let flags: String = store
        .conn()
        .query_row(
            "SELECT group_concat(break_before, '') FROM
             (SELECT break_before FROM points ORDER BY ts_ms)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    // t0, t1 (kept copy), t2 (other day), t3, t4.
    assert_eq!(flags, "01110");
}

/// Copies a few centimetres apart (rounding by another app version) are the same fix: no break.
#[test]
fn migration_4_ignores_rounding_between_copies() {
    let db = TempDb::new("migrate-4-rounding");
    let t = |k: i64| D14 + k * 20_000;
    {
        let conn = open_v3(&db);
        add(&conn, &seed_at(UUID_B, t(0), (-400.0, 0.0), false));
        add(&conn, &seed_at(UUID_B, t(1), (0.0, 300.0), false));
        add(&conn, &seed_at(UUID_A, t(1), (0.03, 300.02), false));
        add(&conn, &seed_at(UUID_B, t(2), (400.0, 0.0), false));
    }
    let store = Store::open(&db.0).unwrap();
    assert_eq!(
        scalar(
            store.conn(),
            "SELECT count(*) FROM points WHERE break_before = 1"
        ),
        0
    );
}

/// Ingest follows the same rule: a duplicate carrying `trackex_break` sets `break_before` on the
/// stored point and clears that day's geometry; a duplicate without it changes nothing.
#[test]
fn duplicate_import_with_a_break_sets_it_on_the_stored_point() {
    let db = TempDb::new("ingest-break");
    let mut store = Store::open(&db.0).unwrap();
    let p = seed("import", D14, Source::Health, false);
    let counts = store_batch_counts(store.conn_mut(), std::slice::from_ref(&p)).unwrap();
    assert_eq!(counts.added, 1);
    let cache = |conn: &Connection| {
        conn.execute(
            "INSERT OR REPLACE INTO day_geometry (day, level, geojson, vertex_count)
             VALUES ('2026-06-14', 0, '{}', 0)",
            [],
        )
        .unwrap();
    };
    let geometry = |conn: &Connection| scalar(conn, "SELECT count(*) FROM day_geometry");
    let flag = |conn: &Connection| scalar(conn, "SELECT break_before FROM points");

    cache(store.conn());
    let counts = store_batch_counts(store.conn_mut(), std::slice::from_ref(&p)).unwrap();
    assert_eq!(
        counts,
        BatchCounts {
            added: 0,
            dropped_deleted: 0
        }
    );
    assert_eq!((flag(store.conn()), geometry(store.conn())), (0, 1));

    let with_break = seed("import", D14, Source::Health, true);
    let counts = store_batch_counts(store.conn_mut(), &[with_break]).unwrap();
    assert_eq!(counts.added, 0);
    assert_eq!((flag(store.conn()), geometry(store.conn())), (1, 0));
    assert_eq!(scalar(store.conn(), "SELECT count(*) FROM points"), 1);
}

/// The cache lives under the stored row's day, so a replay at another UTC offset (its own local
/// day differs) still clears the stored day and the track breaks there.
#[test]
fn duplicate_break_at_another_offset_clears_the_stored_points_day() {
    let db = TempDb::new("ingest-break-offset");
    let mut store = Store::open(&db.0).unwrap();
    // 2026-06-14T00:10:00Z at +00:00 is 2026-06-14; the same instant at -01:00 is 2026-06-13.
    let ts_ms = D14 - 8 * 3_600_000 - 50 * 60_000;
    let mut stored = seed("import", ts_ms, Source::Health, false);
    stored.utc_offset_min = 0;
    store_batch_counts(store.conn_mut(), &[stored]).unwrap();
    store
        .conn()
        .execute(
            "INSERT INTO day_geometry (day, level, geojson, vertex_count)
             VALUES ('2026-06-14', 0, '{}', 0), ('2026-06-13', 0, '{}', 0)",
            [],
        )
        .unwrap();

    let mut replay = seed("import", ts_ms, Source::Health, true);
    replay.utc_offset_min = -60;
    let counts = store_batch_counts(store.conn_mut(), &[replay]).unwrap();
    assert_eq!(counts.added, 0);
    assert_eq!(scalar(store.conn(), "SELECT break_before FROM points"), 1);
    assert_eq!(
        scalar(
            store.conn(),
            "SELECT count(*) FROM day_geometry WHERE day = '2026-06-14'"
        ),
        0,
        "the stored point's day must be cleared"
    );
}

/// The geometry clear of migration 4 looks deleted keys up by (source, ts_ms) through an index,
/// so its time scales with the import rows, not import rows times deleted keys.
#[test]
fn migration_4_geometry_clear_uses_an_index_on_deleted_keys() {
    let db = TempDb::new("migrate-4-plan");
    let store = Store::open(&db.0).unwrap();
    let sql: String = migrations::MIGRATIONS[3]
        .lines()
        .filter(|l| !l.trim_start().starts_with("--"))
        .collect::<Vec<_>>()
        .join("\n");
    let clear = sql
        .split(';')
        .map(str::trim)
        .find(|s| s.starts_with("DELETE FROM day_geometry"))
        .expect("geometry clear statement");
    let mut stmt = store
        .conn()
        .prepare(&format!("EXPLAIN QUERY PLAN {clear}"))
        .unwrap();
    let rows: Vec<String> = stmt
        .query_map([], |r| r.get::<_, String>(3))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    let plan = rows.join("\n");
    assert!(
        rows.iter()
            .any(|r| r.starts_with("SEARCH d USING") && r.contains("deleted_keys_by_source")),
        "{plan}"
    );
    assert!(
        !rows
            .iter()
            .any(|r| r == "SCAN d" || r.starts_with("SCAN d ")),
        "{plan}"
    );
}
