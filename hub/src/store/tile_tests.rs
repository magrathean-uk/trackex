// SPDX-License-Identifier: Apache-2.0

//! Batched box retaking and grouped tile eviction (issue #138). Synthetic data only.

use super::*;
use crate::store::Store;

fn temp_store(name: &str) -> (Store, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("trackex-batch-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let store = Store::open(&dir.join("hub.sqlite")).unwrap();
    (store, dir)
}

const DAYS: [&str; 4] = ["2026-06-10", "2026-06-11", "2026-06-12", "2026-06-13"];

/// Five boxes for each of [`DAYS`], then the points of all but the last day removed, so their boxes
/// wait to be retaken.
fn boxes_to_retake(conn: &Connection) {
    for (d, day) in DAYS.iter().enumerate() {
        for i in 0..5 {
            let ts = i64::try_from(d * 100 + i).unwrap();
            conn.execute(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                 horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('d', ?1, 0, ?2, ?3, ?4, 5.0, 5.0, -1.0, 'phone', 0, 0, 0)",
                params![ts, day, 10.0 + d as f64, 20.0 + i as f64],
            )
            .unwrap();
        }
    }
    conn.execute("DELETE FROM points WHERE day < ?1", params![DAYS[3]])
        .unwrap();
}

fn nodes(conn: &Connection) -> Vec<(i64, Vec<u8>)> {
    let mut stmt = conn
        .prepare("SELECT nodeno, data FROM day_bounds_node ORDER BY nodeno")
        .unwrap();
    let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    rows.collect::<Result<_, _>>().unwrap()
}

/// Counts the node rewrites of the clean-up: the R*Tree itself replaces rows and never updates one.
fn count_cleanups(conn: &Connection) {
    conn.execute_batch(
        "CREATE TEMP TABLE cleaned (nodeno INTEGER);
         CREATE TEMP TRIGGER count_cleaned AFTER UPDATE ON main.day_bounds_node
         BEGIN INSERT INTO cleaned VALUES (OLD.nodeno); END;",
    )
    .unwrap();
}

fn cleanups(conn: &Connection) -> i64 {
    conn.query_row("SELECT count(*) FROM cleaned", [], |r| r.get(0))
        .unwrap()
}

#[test]
fn tiles_a_batch_retake_cleans_once_and_leaves_the_bytes_of_one_day_at_a_time() {
    let (one, one_dir) = temp_store("single");
    let (all, all_dir) = temp_store("batched");
    for store in [&one, &all] {
        boxes_to_retake(store.conn());
        count_cleanups(store.conn());
    }
    for day in &DAYS[..3] {
        retake_bounds(one.conn(), day).unwrap();
    }
    retake_bounds_batch(all.conn(), DAYS[..3].iter().copied()).unwrap();
    assert_eq!(nodes(all.conn()), nodes(one.conn()));
    // Twenty boxes fit the root node: cleaned once a day on its own, once for the batch.
    assert_eq!((cleanups(one.conn()), cleanups(all.conn())), (3, 1));
    assert_eq!(clear_spare_cells(all.conn()).unwrap(), 0);
    assert_eq!(day_boxes(all.conn(), DAYS[3]).unwrap().len(), 5);
    for day in &DAYS[..3] {
        assert!(day_boxes(all.conn(), day).unwrap().is_empty());
    }
    retake_bounds_batch(all.conn(), std::iter::empty()).unwrap();
    assert_eq!(cleanups(all.conn()), 1, "no day, no clean-up");
    drop((one, all));
    let _ = std::fs::remove_dir_all(one_dir);
    let _ = std::fs::remove_dir_all(all_dir);
}

#[test]
fn tiles_a_batch_retake_rolls_back_whole() {
    let (store, dir) = temp_store("rollback");
    let conn = store.conn();
    boxes_to_retake(conn);
    let before = nodes(conn);

    // The caller's transaction is dropped after the batch.
    let tx = conn.unchecked_transaction().unwrap();
    retake_bounds_batch(&tx, DAYS[..3].iter().copied()).unwrap();
    assert_ne!(nodes(&tx), before);
    drop(tx);
    assert_eq!(nodes(conn), before);

    // The clean-up at the end fails: the boxes already taken out come back.
    conn.execute_batch(
        "CREATE TEMP TRIGGER refuse_clean AFTER UPDATE ON main.day_bounds_node
         BEGIN SELECT RAISE(ABORT, 'refused'); END;",
    )
    .unwrap();
    assert!(retake_bounds_batch(conn, DAYS[..3].iter().copied()).is_err());
    assert_eq!(nodes(conn), before);
    assert_eq!(day_boxes(conn, DAYS[0]).unwrap().len(), 5);
    assert!(conn.is_autocommit(), "no savepoint left open");
    drop(store);
    let _ = std::fs::remove_dir_all(dir);
}

const LOOSE: Budget = Budget {
    rows: 10_000,
    bytes: 1 << 30,
};

/// The keys (`x`) of the stored tiles, oldest first.
fn stored_keys(conn: &Connection) -> Vec<u32> {
    let mut stmt = conn.prepare("SELECT x FROM tiles ORDER BY stored").unwrap();
    let rows = stmt.query_map([], |r| r.get(0)).unwrap();
    rows.collect::<Result<_, _>>().unwrap()
}

fn totals(conn: &Connection) -> (i64, i64) {
    conn.query_row(
        "SELECT count(*), coalesce(sum(length(payload)), 0) FROM tiles",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .unwrap()
}

#[test]
fn tiles_eviction_count_is_the_shortest_prefix_under_both_limits() {
    let budget = |rows, bytes| Budget { rows, bytes };
    let lengths = [5, 1, 40, 2];
    let size = (4, 48);
    assert_eq!(eviction_count(&lengths, size, budget(4, 48)), 0);
    assert_eq!(eviction_count(&lengths, size, budget(4, 47)), 1);
    assert_eq!(eviction_count(&lengths, size, budget(4, 43)), 1);
    assert_eq!(eviction_count(&lengths, size, budget(4, 42)), 2);
    assert_eq!(eviction_count(&lengths, size, budget(4, 41)), 3);
    assert_eq!(eviction_count(&lengths, size, budget(1, 48)), 3, "rows");
    assert_eq!(eviction_count(&lengths, size, budget(3, 2)), 3, "bytes");
    assert_eq!(eviction_count(&lengths, size, budget(4, 0)), 4);
    assert_eq!(eviction_count(&lengths[..2], size, budget(1, 0)), 2);
}

/// Mixed sizes over more than two read batches, against a model that drops one tile at a time.
#[test]
fn tiles_grouped_eviction_keeps_the_newest_suffix_within_both_limits() {
    let (store, dir) = temp_store("evict");
    let conn = store.conn();
    let size = |i: u32| 1 + (i as usize * 37) % 101;
    let tx = conn.unchecked_transaction().unwrap();
    for i in 0..700 {
        put_within(&tx, (16, i, 0), "\"t\"", &vec![1; size(i)], LOOSE).unwrap();
    }
    // Put again: now the newest.
    put_within(&tx, (16, 0, 0), "\"t\"", &vec![1; size(0)], LOOSE).unwrap();
    tx.commit().unwrap();
    let mut held: Vec<u32> = (1..700).chain([0]).collect();
    assert_eq!(stored_keys(conn), held);

    for (step, budget) in [
        // Bytes decide, past one read batch.
        Budget {
            rows: 700,
            bytes: 9_000,
        },
        // Rows decide.
        Budget {
            rows: 20,
            bytes: 9_000,
        },
    ]
    .into_iter()
    .enumerate()
    {
        let key = 1_000 + u32::try_from(step).unwrap();
        put_within(conn, (16, key, 0), "\"t\"", &[1; 50], budget).unwrap();
        held.push(key);
        let bytes = |held: &[u32]| -> usize {
            held.iter()
                .map(|&i| if i >= 1_000 { 50 } else { size(i) })
                .sum()
        };
        while held.len() as i64 > budget.rows || bytes(&held) as i64 > budget.bytes {
            held.remove(0);
        }
        assert_eq!(stored_keys(conn), held, "step {step}");
        assert_eq!(cache_size(conn).unwrap(), totals(conn), "step {step}");
    }

    // A tile over the byte budget on its own takes everything, itself included.
    let tiny = Budget { rows: 20, bytes: 9 };
    put_within(conn, (16, 2_000, 0), "\"t\"", &[1; 10], tiny).unwrap();
    assert!(stored_keys(conn).is_empty());
    assert_eq!(cache_size(conn).unwrap(), (0, 0));
    drop(store);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn tiles_a_failed_eviction_keeps_the_cache_as_it_was() {
    let (store, dir) = temp_store("atomic");
    let conn = store.conn();
    for i in 0..5 {
        put_within(conn, (16, i, 0), "\"t\"", &[1; 10], LOOSE).unwrap();
    }
    // One tile of the group refuses to go.
    conn.execute_batch(
        "CREATE TEMP TRIGGER refuse_evict BEFORE DELETE ON main.tiles WHEN OLD.x = 1
         BEGIN SELECT RAISE(ABORT, 'refused'); END;",
    )
    .unwrap();
    let budget = Budget {
        rows: 3,
        bytes: 100,
    };
    assert!(put_within(conn, (16, 9, 0), "\"t\"", &[1; 10], budget).is_err());
    assert_eq!(stored_keys(conn), [0, 1, 2, 3, 4]);
    assert_eq!(cache_size(conn).unwrap(), (5, 50));
    assert!(conn.is_autocommit(), "no savepoint left open");
    drop(store);
    let _ = std::fs::remove_dir_all(dir);
}
