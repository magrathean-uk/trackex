//! Ingestion with and without the recovery delta: the same stored rows, and the same ordered
//! delta after an interrupted managed input is retried. Also the successor day after a removal.
//! Synthetic history only.

use std::path::Path;

use rusqlite::types::Value;

use super::*;
use crate::api::delete_keys::KeySet;
use crate::recovery::witness::{
    Witness,
    fault::{self, Mode, Step},
};
use crate::store::{Store, migrations};

/// 2026-06-14T11:00:00Z.
const T0: i64 = 1_781_434_800_000;

fn at(second: i64, source: Source) -> NewPoint {
    NewPoint {
        device_id: "watch-a".into(),
        ts_ms: T0 + second * 1_000,
        utc_offset_min: 0,
        lat: 50.0,
        lon: 10.0,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 1.0,
        course: -1.0,
        source,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

/// An imported point whose key every database here has tombstoned.
fn deleted_import() -> NewPoint {
    NewPoint {
        device_id: "import".into(),
        ..at(25, Source::Gpx)
    }
}

/// The batches in upload order: out of order, with a duplicate inside a batch, a tombstoned key,
/// a gap, and later a break on a stored point, a repeated gap and a repeated point.
fn batches() -> [(Vec<NewPoint>, Vec<WatchPrivacyGap>); 2] {
    let gap = || WatchPrivacyGap {
        device_id: "watch-a".into(),
        after_ms: T0 + 15_000,
    };
    let phone = at(5, Source::Phone);
    [
        (
            vec![
                at(40, Source::Watch),
                phone.clone(),
                at(10, Source::Watch),
                phone.clone(),
                at(20, Source::Watch),
                deleted_import(),
            ],
            vec![gap()],
        ),
        (
            vec![
                NewPoint {
                    break_before: true,
                    ..phone
                },
                at(30, Source::Watch),
                at(10, Source::Watch),
            ],
            vec![gap()],
        ),
    ]
}

fn tombstone(conn: &Connection) {
    conn.execute(
        "INSERT INTO deleted_keys VALUES ('import', ?1, 'gpx')",
        params![T0 + 25_000],
    )
    .unwrap();
}

/// Every row the ingest writes or that its triggers keep.
fn dump(conn: &Connection) -> Vec<Vec<Value>> {
    let mut rows = Vec::new();
    for sql in [
        "SELECT * FROM points ORDER BY device_id, ts_ms, source",
        "SELECT * FROM deleted_keys ORDER BY device_id, ts_ms, source",
        "SELECT * FROM watch_privacy_gap ORDER BY device_id, t_ms",
        "SELECT day, point_count, generation FROM day_index ORDER BY day",
    ] {
        let mut stmt = conn.prepare(sql).unwrap();
        let columns = stmt.column_count();
        let found = stmt
            .query_map([], |row| (0..columns).map(|i| row.get(i)).collect())
            .unwrap();
        rows.extend(found.map(Result::unwrap));
    }
    rows
}

fn memory() -> Connection {
    let mut conn = Connection::open_in_memory().unwrap();
    migrations::migrate(&mut conn).unwrap();
    tombstone(&conn);
    conn
}

#[test]
fn rows_are_the_same_with_and_without_the_delta_across_interruption_and_retry() {
    let (mut plain, mut captured) = (memory(), memory());
    let mut deltas = Vec::new();
    for (batch, gaps) in batches() {
        // Interrupted before the commit: neither way leaves a row behind.
        let before = dump(&plain);
        let tx = plain.transaction().unwrap();
        apply_batch(&tx, &batch, &gaps, None).unwrap();
        drop(tx);
        let tx = captured.transaction().unwrap();
        let lost = store_batch_tx(&tx, &batch, &gaps).unwrap().1;
        drop(tx);
        assert_eq!(dump(&plain), before);
        assert_eq!(dump(&captured), before);

        let tx = plain.transaction().unwrap();
        let without = apply_batch(&tx, &batch, &gaps, None).unwrap();
        tx.commit().unwrap();
        let tx = captured.transaction().unwrap();
        let (with, delta) = store_batch_tx(&tx, &batch, &gaps).unwrap();
        tx.commit().unwrap();
        assert_eq!(without, with);
        assert_eq!(dump(&plain), dump(&captured));
        assert_eq!(
            serde_json::to_vec(&delta).unwrap(),
            serde_json::to_vec(&lost).unwrap(),
            "the retry records what the interrupted attempt would have"
        );
        deltas.push(delta);

        // Delivered again after the commit: nothing changes and nothing is recorded.
        let stored = dump(&plain);
        assert_eq!(apply_batch(&plain, &batch, &gaps, None).unwrap().added, 0);
        let (_, again) = store_batch_tx(&captured, &batch, &gaps).unwrap();
        assert!(again.points.is_empty() && again.flags.is_empty());
        assert!(again.watch_privacy_gaps.is_empty());
        assert_eq!(dump(&plain), stored);
        assert_eq!(dump(&captured), stored);
    }
    let seconds: Vec<Vec<i64>> = deltas
        .iter()
        .map(|d| d.points.iter().map(|p| (p.ts_ms - T0) / 1_000).collect())
        .collect();
    assert_eq!(seconds, [vec![40, 5, 10, 20], vec![30]], "batch order");
    assert_eq!((deltas[0].flags.len(), deltas[1].flags.len()), (0, 1));
    assert_eq!(deltas[0].watch_privacy_gaps.len(), 1);
    assert!(deltas[1].watch_privacy_gaps.is_empty());
}

fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;

    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

/// A managed input that is interrupted before its commit and retried stores the plain rows and
/// publishes the ordered delta of an uninterrupted capture.
#[test]
fn an_interrupted_managed_input_retries_to_the_plain_rows_and_the_same_delta() {
    let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "trackex-capture-{}",
        crate::auth::token::new_uuid()
    ));
    private_dir(&dir);
    let [authority, journal, deltas] = ["authority", "journal", "deltas"].map(|name| {
        let root = dir.join(name);
        private_dir(&root);
        root
    });
    let database = journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &conn).unwrap();
    witness.enrol_fresh(&mut conn, true).unwrap();
    // A witnessed import undo leaves the same tombstone as the plain databases have.
    let undone = KeySet {
        source: Source::Gpx,
        run: "synthetic-run".into(),
        ts_ms: vec![T0 + 25_000],
    };
    witness.import_undo(&mut conn, "undo-0", &undone).unwrap();
    drop(witness);
    let mut plain = memory();
    let mut captured = memory();

    for (i, (batch, gaps)) in batches().into_iter().enumerate() {
        let tx = plain.transaction().unwrap();
        apply_batch(&tx, &batch, &gaps, None).unwrap();
        tx.commit().unwrap();
        let tx = captured.transaction().unwrap();
        let (_, expected) = store_batch_tx(&tx, &batch, &gaps).unwrap();
        tx.commit().unwrap();

        let operation = format!("input-{i}");
        let before = dump(&conn);
        let accept = |conn: &mut Connection| {
            Witness::lock(&authority, &journal, conn)
                .unwrap()
                .accept_input_with_gaps(conn, &deltas, &operation, &batch, &gaps, None)
        };
        fault::arm(&database, Step::SqliteCommit, Mode::Fail);
        assert!(accept(&mut conn).is_err(), "no acknowledgement");
        assert_eq!(dump(&conn), before, "nothing stored");
        let receipt = accept(&mut conn).unwrap();
        assert_eq!(accept(&mut conn).unwrap(), receipt);
        assert_eq!(dump(&conn), dump(&plain));
        assert_eq!(
            std::fs::read(deltas.join(&receipt.delta_digest)).unwrap(),
            serde_json::to_vec(&expected).unwrap()
        );
    }
    drop(conn);
    std::fs::remove_dir_all(&dir).unwrap();
}

/// Removing a fix renews the next fix's day only when that hands the next fix its break back.
#[test]
fn a_removal_marks_the_successor_day_only_when_its_break_moves() {
    let next_day = NewPoint {
        utc_offset_min: 840,
        ..at(100, Source::Watch)
    };
    let gap = [WatchPrivacyGap {
        device_id: "watch-a".into(),
        after_ms: T0 + 10_000,
    }];
    let cases: [(&[i64], &[i64], bool); 3] = [
        // The removed fix was the first after the gap.
        (&[0, 50], &[50], true),
        // An earlier fix consumed the gap and stays.
        (&[0, 20, 50], &[50], false),
        // Both fixes after the gap go at once.
        (&[0, 30, 50], &[30, 50], true),
    ];
    for (before, removed, moves) in cases {
        let conn = memory();
        let mut points: Vec<NewPoint> = before.iter().map(|&s| at(s, Source::Watch)).collect();
        points.push(next_day.clone());
        store_batch_tx(&conn, &points, &gap).unwrap();
        for &second in removed {
            conn.execute(
                "DELETE FROM points WHERE ts_ms = ?1",
                params![T0 + second * 1_000],
            )
            .unwrap();
        }
        let mut days = BTreeSet::new();
        for &second in removed {
            watch_gap_successor_changed(&conn, "watch-a", T0 + second * 1_000, &mut days).unwrap();
        }
        let expected: &[&str] = if moves { &["2026-06-15"] } else { &[] };
        assert_eq!(Vec::from_iter(&days), expected, "{before:?} - {removed:?}");
    }
}
