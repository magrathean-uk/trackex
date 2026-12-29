//! Visit points (`event` arrived or left) are stop markers: migration 9 makes every day holding one
//! rebuild its summary, geometry and tiles under the new segment rule, leaves the other days and
//! every stored point as they were, and the rebuilt day draws no line to a visit point.

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use hub::geo::day::day_lines;
use hub::geo::gaps::DeletedGaps;
use hub::store::geometry;
use hub::store::{Store, migrations};
use rusqlite::{Connection, params, types::Value};

struct TempDb(PathBuf);

impl TempDb {
    fn new(tag: &str) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = format!("trackex-visits-{tag}-{}-{n}.sqlite", std::process::id());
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

/// 2026-06-14T00:00:00Z.
const D14: i64 = 1_781_395_200_000;
const DAY_MS: i64 = 86_400_000;

fn add(conn: &Connection, ts_ms: i64, lat: f64, lon: f64, event: Option<&str>) {
    conn.execute(
        "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
             horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
         VALUES ('d', ?1, 0, ?2, ?3, ?4, NULL, 5.0, 1.0, -1.0, 'phone', ?5, 0, 0, 0)",
        params![
            ts_ms,
            hub::store::points::day_key(ts_ms, 0),
            lat,
            lon,
            event
        ],
    )
    .unwrap();
}

/// A zoom 10 tile over the synthetic walks (50.00 N, 10.00 E).
const TILE: (u8, u32, u32) = (10, 540, 347);

/// The (day, generation) pairs whose boxes touch [`TILE`]: what its validator hashes.
fn touching(conn: &Connection) -> Vec<(String, i64)> {
    let (z, x, y) = TILE;
    hub::store::tiles::touching(conn, z, x, y).unwrap()
}

fn scalar(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(sql, [], |r| r.get(0)).unwrap()
}

/// Every stored column of every point, typed, in row order.
fn rows(conn: &Connection) -> Vec<Vec<Value>> {
    let mut stmt = conn.prepare("SELECT * FROM points ORDER BY id").unwrap();
    let columns = stmt.column_count();
    stmt.query_map([], |r| (0..columns).map(|i| r.get::<_, Value>(i)).collect())
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn generations(conn: &Connection) -> Vec<(String, i64)> {
    let mut stmt = conn
        .prepare("SELECT day, generation FROM day_index ORDER BY day")
        .unwrap();
    stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

#[test]
fn migration_9_rebuilds_only_days_with_visit_points_and_keeps_every_point() {
    let db = TempDb::new("migrate-9");
    let (before, points_before);
    {
        let conn = Connection::open(&db.0).unwrap();
        for (i, sql) in migrations::MIGRATIONS[..8].iter().enumerate() {
            conn.execute_batch(sql).unwrap();
            conn.pragma_update(None, "user_version", i as i64 + 1)
                .unwrap();
        }
        // Day 14: a walk east, an `arrived` estimate 350 m north of it, then the walk on from a
        // `left` estimate at the same spot. Day 15: a plain walk.
        for k in 0..3 {
            add(&conn, D14 + k * 10_000, 50.0, 10.0 + k as f64 * 1e-4, None);
        }
        add(&conn, D14 + 30_000, 50.003_15, 10.000_2, Some("arrived"));
        add(&conn, D14 + 300_000, 50.003_15, 10.000_2, Some("left"));
        for k in 0..2 {
            add(
                &conn,
                D14 + 310_000 + k * 10_000,
                50.0,
                10.0003 + k as f64 * 1e-4,
                None,
            );
        }
        for k in 0..3 {
            add(
                &conn,
                D14 + DAY_MS + k * 10_000,
                50.0,
                10.0 + k as f64 * 1e-4,
                None,
            );
        }
        for day in ["2026-06-14", "2026-06-15"] {
            for level in 0..=3 {
                conn.execute(
                    "INSERT INTO day_geometry (day, level, geojson, vertex_count)
                     VALUES (?1, ?2, '{}', 0)",
                    params![day, level],
                )
                .unwrap();
                conn.execute(
                    "INSERT INTO day_line_boxes (day, level, boxes) VALUES (?1, ?2, x'00')",
                    params![day, level],
                )
                .unwrap();
            }
            conn.execute(
                "INSERT INTO day_summary (day, generation, distance_m, duration_s, max_speed_mps,
                     point_count)
                 SELECT day, generation, 1.0, 1, NULL, point_count FROM day_index WHERE day = ?1",
                params![day],
            )
            .unwrap();
        }
        // A tile built before the migration over both days (the cache `tiles` holds the validator
        // it was built at, a hash of the (day, generation) pairs touching it).
        let (z, x, y) = TILE;
        let built_at = touching(&conn);
        assert_eq!(
            built_at.len(),
            2,
            "the tile reaches both days: {built_at:?}"
        );
        conn.execute(
            "INSERT INTO tiles (z, x, y, etag, payload) VALUES (?1, ?2, ?3, ?4, x'01')",
            params![z, x, y, format!("{built_at:?}")],
        )
        .unwrap();
        before = generations(&conn);
        points_before = rows(&conn);
    }

    // Migration 9 first: it leaves the stored tile in place but moves the validator input of day
    // 14, so the tile no longer matches and is drawn again on its next read.
    let mut upgraded = Connection::open(&db.0).unwrap();
    let built_at = touching(&upgraded);
    migrations::migrate_to(&mut upgraded, 9).unwrap();
    assert_eq!(rows(&upgraded), points_before);
    let rebuilt_for = touching(&upgraded);
    assert_eq!(scalar(&upgraded, "SELECT count(*) FROM tiles"), 1);
    let stored: String = upgraded
        .query_row("SELECT etag FROM tiles", [], |r| r.get(0))
        .unwrap();
    assert_eq!(stored, format!("{built_at:?}"));
    assert_ne!(
        stored,
        format!("{rebuilt_for:?}"),
        "the tile validator did not move"
    );
    assert_eq!(rebuilt_for[0], (built_at[0].0.clone(), built_at[0].1 + 1));
    assert_eq!(rebuilt_for[1], built_at[1], "day 15 keeps its generation");

    // Up to migration 15: 16 drops every built line again (the coarse-level guards).
    migrations::migrate_to(&mut upgraded, 15).unwrap();
    let conn = &upgraded;
    assert_eq!(migrations::version(conn).unwrap(), 15);

    let after = generations(conn);
    assert_eq!(after[0].1, before[0].1 + 1, "day 14 has a new generation");
    assert_eq!(after[1], before[1], "day 15 is untouched");
    for (table, day, rows) in [
        ("day_geometry", "2026-06-14", 0),
        ("day_line_boxes", "2026-06-14", 0),
        ("day_geometry", "2026-06-15", 4),
        ("day_line_boxes", "2026-06-15", 4),
    ] {
        assert_eq!(
            scalar(
                conn,
                &format!("SELECT count(*) FROM {table} WHERE day = '{day}'")
            ),
            rows,
            "{table} {day}"
        );
    }
    let current_summaries = geometry::day_rows(conn, "2026-06-14", "2026-06-15", None, 10)
        .unwrap()
        .into_iter()
        .map(|r| (r.day, r.summary.is_some()))
        .collect::<Vec<_>>();
    assert_eq!(
        current_summaries,
        [
            ("2026-06-14".to_owned(), false),
            ("2026-06-15".to_owned(), true)
        ]
    );
    assert_eq!(points_before.len(), 10);
    assert_eq!(rows(conn), points_before);

    // The rebuilt day draws two lines, neither reaching the estimate.
    let points = geometry::day_points(conn, "2026-06-14").unwrap();
    let lines = day_lines(&points, &DeletedGaps::default(), 0);
    assert_eq!(lines.len(), 2);
    assert!(
        lines
            .iter()
            .flat_map(|l| &l.coordinates)
            .all(|[_, lat]| *lat < 50.001)
    );

    // Re-running the statements changes no point and keeps the caches of untouched days.
    conn.execute_batch(migrations::MIGRATIONS[8]).unwrap();
    assert_eq!(rows(conn), points_before);
    let replayed = generations(conn);
    assert_eq!(replayed[0].1, after[0].1 + 1);
    assert_eq!(replayed[1], after[1]);
    assert_eq!(
        scalar(
            conn,
            "SELECT count(*) FROM day_geometry WHERE day = '2026-06-15'"
        ),
        4
    );
    // Migration 16 then drops every built line, so it rebuilds under the coarse-level guards.
    drop(upgraded);
    let store = Store::open(&db.0).unwrap();
    assert_eq!(scalar(store.conn(), "SELECT count(*) FROM day_geometry"), 0);
    assert_eq!(
        scalar(store.conn(), "SELECT count(*) FROM day_line_boxes"),
        0
    );
    assert_eq!(
        migrations::version(store.conn()).unwrap(),
        migrations::LATEST
    );
    assert_eq!(rows(store.conn()), points_before);
    // Later migrations may raise a generation, never lower it.
    for (now, then) in generations(store.conn()).iter().zip(&replayed) {
        assert_eq!(now.0, then.0);
        assert!(now.1 >= then.1, "{now:?} {then:?}");
    }
}
