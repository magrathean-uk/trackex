//! A day after a Watch privacy gap gets a new generation only when the derived break of its
//! first point changes: across upload order, mixed UTC offsets and repeated uploads. Removal is
//! covered beside the ingest code and both ingest routes in `ingest_capture.rs`. Synthetic
//! history only.

use std::collections::BTreeSet;

use hub::api::ingest::{WatchPrivacyGap, store_batch};
use hub::store::points::{NewPoint, Source};
use hub::store::{geometry, migrations};
use rusqlite::{Connection, params};

/// 2026-06-14T22:00:00Z: at offset 0 on the 14th, at +14:00 on the 15th.
const T0: i64 = 1_781_474_400_000;
const NEXT: &str = "2026-06-15";

/// A Watch fix `second` seconds after [`T0`], on the 15th when `next_day`.
fn watch(second: i64, next_day: bool) -> NewPoint {
    NewPoint {
        device_id: "watch-a".into(),
        ts_ms: T0 + second * 1_000,
        utc_offset_min: if next_day { 840 } else { 0 },
        lat: 50.0,
        lon: 10.0,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 1.0,
        course: -1.0,
        source: Source::Watch,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

fn history(points: &[NewPoint], gaps: &[i64]) -> Connection {
    let mut conn = Connection::open_in_memory().unwrap();
    migrations::migrate(&mut conn).unwrap();
    for &second in gaps {
        let gap = WatchPrivacyGap {
            device_id: "watch-a".into(),
            after_ms: T0 + second * 1_000,
        };
        conn.execute(
            "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES (?1, ?2)",
            params![gap.device_id, gap.after_ms],
        )
        .unwrap();
    }
    store_batch(&mut conn, points).unwrap();
    conn
}

fn generation(conn: &Connection) -> i64 {
    conn.query_row(
        "SELECT generation FROM day_index WHERE day = ?1",
        [NEXT],
        |row| row.get(0),
    )
    .unwrap()
}

/// The effective break flags of the 15th, by timestamp.
fn breaks(conn: &Connection) -> BTreeSet<(i64, bool)> {
    geometry::day_points(conn, NEXT)
        .unwrap()
        .iter()
        .map(|p| (p.ts_ms, p.break_before))
        .collect()
}

/// Stores `batch` and checks that the generation of the 15th moves exactly when its flags do.
fn assert_step(conn: &mut Connection, batch: &[NewPoint], moves: bool, what: &str) {
    let (flags, before) = (breaks(conn), generation(conn));
    geometry::put(conn, NEXT, 0, "{}", 0).unwrap();
    store_batch(conn, batch).unwrap();
    assert_eq!(breaks(conn) != flags, moves, "{what}: flags");
    assert_eq!(generation(conn) != before, moves, "{what}: generation");
    assert_eq!(
        geometry::has(conn, NEXT, 0).unwrap(),
        !moves,
        "{what}: lines"
    );
}

#[test]
fn a_gap_an_earlier_fix_already_consumed_leaves_the_successor_day_alone() {
    let mut conn = history(&[watch(20, false), watch(100, true)], &[10]);
    assert_step(&mut conn, &[watch(50, false)], false, "after the consumer");
    assert_step(&mut conn, &[watch(50, false)], false, "repeated upload");
    // Before the gap, so it takes nothing over either.
    assert_step(&mut conn, &[watch(5, false)], false, "before the gap");
}

#[test]
fn a_fix_that_takes_the_break_over_renews_the_successor_day() {
    let mut conn = history(&[watch(0, false), watch(100, true)], &[10]);
    assert_step(&mut conn, &[watch(50, false)], true, "takes over");
    assert_step(&mut conn, &[watch(50, false)], false, "repeated upload");
    assert_step(&mut conn, &[watch(30, false)], false, "earlier successor");
}

#[test]
fn a_successor_broken_for_another_reason_keeps_its_generation() {
    // A later gap still precedes it.
    let mut conn = history(&[watch(0, false), watch(100, true)], &[10, 80]);
    assert_step(&mut conn, &[watch(50, false)], false, "later gap");
    // Its stored flag breaks it.
    let stored = NewPoint {
        break_before: true,
        ..watch(100, true)
    };
    let mut conn = history(&[watch(0, false), stored], &[10]);
    assert_step(&mut conn, &[watch(50, false)], false, "stored break");
    // An earlier fix of its own day lies before the gap, so the day's edge stays broken.
    let mut conn = history(&[watch(0, true), watch(5, false), watch(100, true)], &[10]);
    assert_step(
        &mut conn,
        &[watch(50, false)],
        false,
        "same-day predecessor",
    );
}

#[test]
fn either_upload_order_and_a_mixed_day_batch_end_with_the_same_flags() {
    let start = [watch(0, false), watch(100, true)];
    let late = [watch(30, false), watch(50, false)];
    let reversed = [late[1].clone(), late[0].clone()];
    for batch in [late.clone(), reversed] {
        let mut conn = history(&start, &[10]);
        assert_step(&mut conn, &batch, true, "both orders");
        assert_eq!(breaks(&conn), BTreeSet::from([(T0 + 100_000, false)]));
    }
    // A batch with a fix on the successor's day as well: that day changes either way.
    let mut conn = history(&start, &[10]);
    assert_step(
        &mut conn,
        &[watch(120, true), watch(50, false)],
        true,
        "mixed days",
    );
}
