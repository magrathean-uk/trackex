//! The bounded predecessor lookup of day detail and the one revision of a tracks page. All fixes
//! are synthetic.

use rusqlite::StatementStatus;

use super::*;
use crate::store::Store;
use crate::store::points::{Source, insert_point};

struct Dir(std::path::PathBuf);

impl Dir {
    fn new(tag: &str) -> Self {
        let dir =
            std::env::temp_dir().join(format!("trackex-history-late-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn database(&self) -> std::path::PathBuf {
        self.0.join("hub.sqlite")
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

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

/// The lookup seeks the day between the point and the longest day before it, so its work does not
/// grow with the history of other days.
#[test]
fn history_the_previous_point_lookup_does_not_read_older_history() {
    let dir = Dir::new("steps");
    let store = Store::open(&dir.database()).unwrap();
    let conn = store.conn();
    let t0 = 1_781_438_400_000_i64;
    let day = crate::store::points::day_key(t0, 0);
    insert_point(conn, &point("d", Source::Phone, t0, 0)).unwrap();
    let steps = || {
        let mut stmt = conn.prepare(PREVIOUS_ON_DAY_SQL).unwrap();
        let found: Option<i64> = stmt
            .query_row(
                rusqlite::params![day, "watch", t0, "d", t0 - DAY_SPAN_MS],
                |r| r.get(0),
            )
            .optional()
            .unwrap();
        assert_eq!(found, None);
        stmt.get_status(StatementStatus::VmStep)
    };
    // One older day first: the seek then always ends on an entry below its bound, not at the
    // start of the index.
    let older = t0 - 10 * 86_400_000;
    insert_point(conn, &point("d", Source::Watch, older, 0)).unwrap();
    let before = steps();
    let tx = conn.unchecked_transaction().unwrap();
    for i in 1..=2_000 {
        let old = older - i * 1_000;
        insert_point(&tx, &point("d", Source::Watch, old, 0)).unwrap();
    }
    tx.commit().unwrap();
    assert_eq!(steps(), before);
    let plan: String = conn
        .query_row(
            &format!("EXPLAIN QUERY PLAN {PREVIOUS_ON_DAY_SQL}"),
            rusqlite::params![day, "watch", t0, "d", t0 - DAY_SPAN_MS],
            |r| r.get(3),
        )
        .unwrap();
    assert!(
        plan.contains("points_by_day (day=? AND ts_ms>? AND ts_ms<?)"),
        "{plan}"
    );
}

/// A later page finds its predecessor at the far end of the longest local day (+14:00 at its
/// start, -14:00 at its end) and at the same instant from another install.
#[test]
fn history_the_previous_point_lookup_reaches_across_offsets_and_ties() {
    let dir = Dir::new("offsets");
    let store = Store::open(&dir.database()).unwrap();
    let conn = store.conn();
    // 2026-06-14T00:00:00Z.
    let midnight = 1_781_395_200_000_i64;
    let first = midnight - 14 * 3_600_000;
    let last = midnight + (24 + 14) * 3_600_000 - 1_000;
    for p in [
        point("a", Source::Gpx, first, 840),
        point("a", Source::Gpx, last, -840),
        point("b", Source::Gpx, last, -840),
    ] {
        insert_point(conn, &p).unwrap();
    }
    conn.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('a', ?1, 'gpx')",
        [midnight],
    )
    .unwrap();
    let day = "2026-06-14";
    let all = geometry::day_points(conn, day).unwrap();
    assert_eq!(all.len(), 3);
    for (from, expected) in [(1, vec![true, false]), (2, vec![false])] {
        let mut page = all[from..].to_vec();
        mark_deleted_gaps(conn, day, &mut page, false).unwrap();
        let breaks: Vec<bool> = page.iter().map(|p| p.break_before).collect();
        assert_eq!(breaks, expected, "page from {from}");
    }
}

/// A deletion committed between the walk and the visit index: the page is walked again, so the
/// validated reply never holds the removed day's lines beside newer counts.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn history_a_deletion_after_the_walk_never_gives_a_mixed_page() {
    let dir = Dir::new("revision");
    let database = dir.database();
    // 09:00 UTC on 2026-06-14.
    let a = 1_781_427_600_000_i64;
    {
        let store = Store::open(&database).unwrap();
        let conn = store.conn();
        for ts in [a, a + 20_000] {
            let mut p = point("d", Source::Phone, ts, 0);
            p.lon += (ts - a) as f64 * 5e-8;
            insert_point(conn, &p).unwrap();
        }
        crate::geo::day::rebuild_day(conn, "2026-06-14").unwrap();
    }
    let state = ApiState::with_clock(database.clone(), Arc::new(|| 0));
    let deleting = database.clone();
    *state.visit_cache().after_day.lock().unwrap() = Some(Box::new(move || {
        let mut store = Store::open(&deleting).unwrap();
        crate::api::delete::delete_day(store.conn_mut(), "2026-06-14").unwrap();
    }));
    let q = TracksQuery {
        period: "day".into(),
        at: Some("2026-06-14".into()),
        lo: "2026-06-14".into(),
        hi: "2026-06-14".into(),
        level: 0,
        key: "tracks|day|2026-06-14|0".into(),
    };
    let reply = tracks_reply(&state, q, None).await.unwrap();
    *state.visit_cache().after_day.lock().unwrap() = None;
    assert!(reply.body.contains(r#""features":[]"#), "{}", reply.body);
    assert!(!reply.partial);
}
