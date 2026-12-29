//! What history reads cost, checked against the results they had before: the cold-day list, the
//! deletion's stored-flag projection, and a benchmark of another way to derive Watch breaks, which
//! the hub does not use.

use std::time::Instant;

use hub::store::points::{NewPoint, Source, insert_point};
use hub::store::{Store, geometry};
use rusqlite::{Connection, StatementStatus, params};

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

#[test]
fn history_a_deletion_reads_stored_breaks_without_the_watch_gaps() {
    let db = Db::new("stored");
    let conn = db.store.conn();
    let day = "2026-06-14";
    for (i, ts) in [0, 20_000, 40_000].into_iter().enumerate() {
        let mut p = point("w", Source::Watch, T0 + ts, 0);
        // A permanent break, as an area purge stores it.
        p.break_before = i == 2;
        insert_point(conn, &p).unwrap();
    }
    conn.execute(
        "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('w', ?1)",
        [T0 + 5_000],
    )
    .unwrap();
    let check = |derived: &[bool]| {
        let read = geometry::day_points(conn, day).unwrap();
        let stored = geometry::day_points_with_ids(conn, day).unwrap();
        assert_eq!(
            read.iter().map(|p| p.break_before).collect::<Vec<_>>(),
            derived
        );
        for (p, (id, q)) in read.iter().zip(&stored) {
            let (ts, flag): (i64, bool) = conn
                .query_row(
                    "SELECT ts_ms, break_before FROM points WHERE id = ?1",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert_eq!((q.ts_ms, q.break_before), (ts, flag));
            assert_eq!(
                NewPoint {
                    break_before: p.break_before,
                    ..q.clone()
                },
                *p
            );
        }
        assert_eq!(read.len(), stored.len());
    };
    check(&[false, true, true]);
    // A late successor takes the derived break over; the stored one stays.
    insert_point(conn, &point("w", Source::Watch, T0 + 10_000, 0)).unwrap();
    check(&[false, true, false, true]);
    let used = plan(conn, &geometry::day_points_with_ids_sql(), [day]);
    assert!(!used.contains("gap"), "{used}");
}

/// The day query with the successors of every gap (as the hub derives them) replaced by a seek of
/// each Watch row's previous point. The same-day rule is left as it is.
fn per_row_sql() -> String {
    let sql = geometry::day_points_sql();
    let start = sql.find("id IN (").unwrap();
    let end = start + sql[start..].find(')').unwrap() + 1;
    let per_row = "EXISTS (SELECT 1 FROM watch_privacy_gap AS old
        WHERE old.device_id = points.device_id AND old.t_ms < points.ts_ms
          AND old.t_ms >= coalesce((SELECT w.ts_ms FROM points AS w
              WHERE w.device_id = points.device_id AND w.source = 'watch'
                AND w.ts_ms < points.ts_ms ORDER BY w.ts_ms DESC LIMIT 1),
              -9223372036854775808))";
    format!("{}{per_row}{}", &sql[..start], &sql[end..])
}

/// `(timestamp, derived break)` of every row, the VM steps and the microseconds taken.
fn measure(conn: &Connection, sql: &str, day: &str) -> (Vec<(i64, bool)>, i32, u128) {
    let started = Instant::now();
    let mut stmt = conn.prepare(sql).unwrap();
    let rows: Vec<(i64, bool)> = stmt
        .query_map(params![day, i64::MAX, 0], |r| Ok((r.get(1)?, r.get(12)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let steps = stmt.get_status(StatementStatus::VmStep);
    (rows, steps, started.elapsed().as_micros())
}

/// For a decision, not a requirement: run with `--release --ignored --nocapture`. The dense and
/// shared-install shapes are where a seek per row can lose.
#[test]
#[ignore = "benchmark: prints the cost of two Watch break derivations"]
fn history_watch_break_derivation_benchmark() {
    // Watch rows, phone rows of the same install between each two of them, gaps.
    for (name, watch, phone, gaps) in [
        ("sparse rows, many old gaps", 64, 0, 5_000),
        ("dense rows, few gaps", 20_000, 0, 500),
        ("phone rows under the same install", 500, 40, 500),
    ] {
        let db = Db::new("watch-bench");
        let conn = db.store.conn();
        let tx = conn.unchecked_transaction().unwrap();
        for i in 0..watch {
            // Two installs, one shared instant and mixed offsets.
            let device = if i % 7 == 0 { "other" } else { "w" };
            let ts = T0 + i * 1_000;
            let offset = if i % 11 == 0 { 840 } else { 0 };
            insert_point(&tx, &point(device, Source::Watch, ts, offset)).unwrap();
            if i % 13 == 0 {
                insert_point(&tx, &point("tie", Source::Watch, ts, 0)).unwrap();
            }
            for k in 0..phone {
                insert_point(&tx, &point(device, Source::Phone, ts + k + 1, offset)).unwrap();
            }
        }
        // Old gaps, then some among the rows, late as far as the rows are concerned.
        for i in 0..gaps {
            let t = if i % 50 == 0 {
                T0 + i % watch * 1_000 + 500
            } else {
                T0 - 30 * 86_400_000 - i
            };
            tx.execute(
                "INSERT OR IGNORE INTO watch_privacy_gap (device_id, t_ms) VALUES ('w', ?1)",
                [t],
            )
            .unwrap();
        }
        tx.commit().unwrap();
        for day in ["2026-06-14", "2026-06-15"] {
            let (now, now_steps, now_us) = measure(conn, &geometry::day_points_sql(), day);
            let (other, other_steps, other_us) = measure(conn, &per_row_sql(), day);
            assert_eq!(other, now, "{name} {day}");
            println!(
                "{name}, {day}, {} rows: now {now_steps} steps {now_us} us, \
                 per row {other_steps} steps {other_us} us",
                now.len()
            );
        }
    }
}
