//! What history reads cost, checked against the results they had before: the cold-day list, the
//! deletion's stored-flag projection, and a benchmark of another way to derive Watch breaks, which
//! the hub does not use.

use hub::store::points::{NewPoint, Source, insert_point};
use hub::store::{Store, geometry};
use rusqlite::{Connection, params};

struct Db {
    dir: std::path::PathBuf,
    store: Store,
}

impl Db {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-cost-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        Self { dir, store }
    }
}

impl Drop for Db {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

// 2026-06-14T12:00:00Z.
const T0: i64 = 1_781_438_400_000;

fn point(device: &str, source: Source, ts_ms: i64, offset_min: i32) -> NewPoint {
    NewPoint {
        device_id: device.into(),
        ts_ms,
        utc_offset_min: offset_min,
        lat: 50.0,
        lon: 10.0,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 5.0,
        course: -1.0,
        source,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

fn plan(conn: &Connection, sql: &str, values: impl rusqlite::Params) -> String {
    conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
        .unwrap()
        .query_map(values, |r| r.get::<_, String>(3))
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap()
        .join("; ")
}

#[test]
fn history_cold_days_seek_below_the_cursor_and_keep_their_order() {
    let db = Db::new("cold");
    let conn = db.store.conn();
    assert!(geometry::cold_days(conn, None, 10).unwrap().is_empty());
    for day in 0..20 {
        insert_point(
            conn,
            &point("d", Source::Phone, T0 + day * 3 * 86_400_000, 0),
        )
        .unwrap();
    }
    let days: Vec<String> = geometry::day_generations(conn)
        .unwrap()
        .into_iter()
        .map(|d| d.0)
        .collect();
    // Some days warm, one emptied: none of them is listed.
    for day in [&days[0], &days[7], &days[19]] {
        geometry::put(conn, day, 0, "{}", 0).unwrap();
    }
    conn.execute("DELETE FROM points WHERE day = ?1", [&days[11]])
        .unwrap();
    let reference = |before: Option<&str>, limit: i64| -> Vec<String> {
        conn.prepare(
            "SELECT d.day FROM day_index d
             WHERE d.point_count > 0 AND (?1 IS NULL OR d.day < ?1)
               AND NOT EXISTS (SELECT 1 FROM day_geometry g WHERE g.day = d.day AND g.level = 0)
             ORDER BY d.day DESC LIMIT ?2",
        )
        .unwrap()
        .query_map(params![before, limit], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
    };
    // Cursors on warm, emptied and failed (still cold) days, between days and past both ends.
    let mut cursors: Vec<Option<&str>> = vec![None, Some("0000-00-00"), Some("9999-99-99")];
    cursors.extend(days.iter().map(|d| Some(d.as_str())));
    cursors.push(Some("2026-06-15"));
    for before in cursors {
        for limit in [0, 1, 3, 100] {
            assert_eq!(
                geometry::cold_days(conn, before, usize::try_from(limit).unwrap()).unwrap(),
                reference(before, limit),
                "{before:?} {limit}"
            );
        }
    }
    let bounded = plan(
        conn,
        &geometry::cold_days_sql(true),
        params![1, "2026-07-01"],
    );
    assert!(
        bounded.contains("SEARCH d USING PRIMARY KEY (day<?)"),
        "{bounded}"
    );
}
