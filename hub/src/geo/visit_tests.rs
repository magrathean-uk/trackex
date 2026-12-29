//! Issue #138: a refresh takes each day's generation and point count from the one day list.
//! Synthetic coordinates only.

use super::*;
use crate::store::Store;
use crate::store::points::{Source, insert_point};
use rusqlite::StatementStatus;

/// 2026-06-14T07:00:00Z.
const START: i64 = 1_781_420_400_000;
const DAY_MS: i64 = 86_400_000;

fn point(day: i64, i: i64) -> NewPoint {
    NewPoint {
        device_id: "d".into(),
        ts_ms: START + day * DAY_MS + i * 20_000,
        utc_offset_min: 0,
        lat: 50.0,
        lon: 10.0 + i as f64 * 0.001,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 5.0,
        course: -1.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

fn store(tag: &str, days: i64) -> (Store, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("trackex-reuse-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let store = Store::open(&dir.join("hub.sqlite")).unwrap();
    for day in 0..days {
        for i in 0..2 {
            insert_point(store.conn(), &point(day, i)).unwrap();
        }
    }
    (store, dir)
}

/// Runs of the cached statement `sql` since the last call.
fn runs(conn: &Connection, sql: &str) -> i32 {
    conn.prepare_cached(sql)
        .unwrap()
        .reset_status(StatementStatus::Run)
}

/// One day list and one point query per changed day with points; no metadata query per day.
#[test]
fn history_visit_refresh_reads_day_metadata_once() {
    let (store, dir) = store("counts", 40);
    let conn = store.conn();
    let list = "SELECT day, generation, point_count FROM day_index ORDER BY day";
    let metadata = "SELECT generation, point_count FROM day_index WHERE day = ?1";
    let points = geometry::day_points_sql();
    let counts = || [list, metadata, points.as_str()].map(|sql| runs(conn, sql));
    counts();

    let cache = VisitCache::default();
    cache.index(conn).unwrap();
    assert_eq!(counts(), [1, 0, 40], "first build");

    cache.index(conn).unwrap();
    assert_eq!(counts(), [1, 0, 0], "nothing changed");

    insert_point(conn, &point(3, 2)).unwrap();
    // Day 5 becomes empty: its row stays, with no points.
    conn.execute("DELETE FROM points WHERE day = '2026-06-19'", [])
        .unwrap();
    counts();
    let index = cache.index_within(conn, 1_000).unwrap().unwrap();
    assert_eq!(counts(), [1, 0, 1], "one changed day, one emptied day");
    assert_eq!(
        index.days_near(50.0, 10.0).len(),
        39,
        "the emptied day is gone"
    );
    assert_eq!(index.days_near(50.0, 10.002).len(), 1, "the new fix is in");

    while !cache.index_some(conn, 1).unwrap() {}
    assert_eq!(counts()[1..], [0, 0]);
    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}

/// `index` on a connection with no transaction open reads one snapshot: a commit during the
/// refresh is not half taken in, and the next refresh reads it.
#[test]
fn history_visit_index_outside_a_transaction_reads_one_snapshot() {
    let (store, dir) = store("snapshot", 2);
    let conn = store.conn();
    let writer = Store::open(&dir.join("hub.sqlite")).unwrap();
    let cache = VisitCache::default();
    let mut once = Some(writer);
    *cache.after_day.lock().unwrap() = Some(Box::new(move || {
        // After the first day (the list's order) is read, the second one gains a fix elsewhere.
        if let Some(writer) = once.take() {
            insert_point(
                writer.conn(),
                &NewPoint {
                    lon: 11.0,
                    ..point(1, 2)
                },
            )
            .unwrap();
        }
    }));
    let seen = cache.index(conn).unwrap();
    assert!(conn.is_autocommit(), "the snapshot is let go");
    assert!(seen.days_near(50.0, 11.0).is_empty(), "not in the snapshot");
    assert_eq!(seen.days_near(50.0, 10.0).len(), 2);
    let next = cache.index(conn).unwrap();
    assert_eq!(next.days_near(50.0, 11.0).len(), 1);
    drop(store);
    let _ = std::fs::remove_dir_all(&dir);
}
