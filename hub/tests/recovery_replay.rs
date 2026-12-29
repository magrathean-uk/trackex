#![cfg(unix)]
use hub::{
    api::ingest::{WatchPrivacyGap, parse_timestamp},
    backup,
    recovery::{
        self,
        replay::{self, Effects, FlagChange, Key, Removal, Revision},
        witness::Witness,
    },
    store::{
        migrations,
        points::{NewPoint, Source, insert_point},
    },
};
use rusqlite::Connection;
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};
struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn point(ts: i64) -> NewPoint {
    NewPoint {
        device_id: "import".into(),
        ts_ms: ts,
        utc_offset_min: 0,
        lat: 1.,
        lon: 2.,
        altitude: None,
        horizontal_accuracy: 1.,
        speed: 0.,
        course: 0.,
        source: Source::Gpx,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: Some("run-1".into()),
    }
}
fn key(ts: i64) -> Key {
    Key {
        device_id: "import".into(),
        ts_ms: ts,
        source: "gpx".into(),
    }
}
/// Put stale derived data and grants beside the history. None of it is digested.
fn seed_caches(db: &Connection) {
    db.execute_batch(
        "INSERT INTO devices VALUES ('old', 'old', X'01', 1, 2, 3, NULL, NULL, NULL);
         INSERT INTO invitations VALUES (X'02', 1, 2, 1, 'old');
         INSERT INTO hub_secret VALUES (1, zeroblob(32));
         INSERT INTO day_geometry VALUES ('1970-01-01', 0, 'stale', 1);
         INSERT INTO day_line_boxes VALUES ('1970-01-01', 0, X'01');
         INSERT INTO day_summary VALUES ('1970-01-01', 1, 10, 1, 1, 99);
         INSERT INTO tiles (z, x, y, etag, payload) VALUES (2, 0, 0, 'stale', X'01');
         UPDATE day_index SET point_count=99;
         INSERT INTO day_bounds VALUES (123, 100, 101, 50, 51, '1970-01-01');",
    )
    .unwrap();
}

/// Rows of each kind [`seed_caches`] leaves, in one order: the seven removed tables, the stale
/// day count, the stale box and the tile cache totals.
fn seeded_rows(db: &Connection) -> Vec<i64> {
    [
        "SELECT count(*) FROM invitations",
        "SELECT count(*) FROM devices",
        "SELECT count(*) FROM hub_secret",
        "SELECT count(*) FROM day_geometry",
        "SELECT count(*) FROM day_line_boxes",
        "SELECT count(*) FROM day_summary",
        "SELECT count(*) FROM tiles",
        "SELECT count(*) FROM day_index WHERE point_count=99",
        "SELECT count(*) FROM day_bounds WHERE id=123",
        "SELECT tile_rows FROM tile_cache_state",
        "SELECT tile_bytes FROM tile_cache_state",
    ]
    .iter()
    .map(|sql| db.query_row(sql, [], |r| r.get(0)).unwrap())
    .collect()
}

fn schema(db: &Connection) -> Vec<(String, String, Option<String>)> {
    db.prepare("SELECT type, name, sql FROM sqlite_schema ORDER BY type, name")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

/// The schema a new database has after the migrations up to `version`.
fn schema_at(version: u32) -> Vec<(String, String, Option<String>)> {
    let mut db = Connection::open_in_memory().unwrap();
    migrations::migrate_to(&mut db, version).unwrap();
    schema(&db)
}

/// Some of the objects migrations 12 and later add.
const ADDED_AFTER_11: [&str; 10] = [
    "watch_privacy_gap",
    "watch_gap_successor",
    "history_changes",
    "history_changes_points_insert",
    "purged_run",
    "history_changes_purged_run_insert",
    "purged_run_by_from",
    "store_mark",
    "store_mark_deleted_keys_insert",
    "rotation_retry",
];

#[test]
fn replay_is_atomic_and_preserves_later_input() {
    let root =
        Temp(std::env::temp_dir().join(format!("trackex-replay-{}", hub::auth::token::new_uuid())));
    fs::create_dir(&root.0).unwrap();
    let root_path = fs::canonicalize(&root.0).unwrap();
    let (authority, journal_dir, out) = (
        root_path.join("authority"),
        root_path.join("journal"),
        root_path.join("out"),
    );
    for dir in [&authority, &journal_dir, &out] {
        fs::create_dir(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut db = Connection::open(journal_dir.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut witness = Witness::lock(&authority, &journal_dir, &db).unwrap();
    witness.enrol_fresh(&mut db, true).unwrap();
    witness
        .issue(&mut db, |tx| {
            insert_point(tx, &point(1)).unwrap();
            insert_point(tx, &point(10)).unwrap();
            Ok(())
        })
        .unwrap();
    // Enrolment needs the current schema. Replace the enrolled file, at the path the witness is
    // bound to, with a database built by migrations 1 to 11 only that holds the same history and
    // marker, so the same witness verifies it.
    drop(db);
    let enrolled = root_path.join("enrolled.sqlite");
    fs::rename(journal_dir.join("db.sqlite"), &enrolled).unwrap();
    let mut db = Connection::open(journal_dir.join("db.sqlite")).unwrap();
    migrations::migrate_to(&mut db, 11).unwrap();
    db.execute(
        "ATTACH DATABASE ?1 AS enrolled",
        [enrolled.to_str().unwrap()],
    )
    .unwrap();
    db.execute_batch(
        "INSERT INTO main.points SELECT * FROM enrolled.points;
         INSERT INTO main.recovery_state SELECT * FROM enrolled.recovery_state;
         DETACH DATABASE enrolled;",
    )
    .unwrap();
    seed_caches(&db);
    assert_eq!(migrations::version(&db).unwrap(), 11);
    assert_eq!(schema(&db), schema_at(11));
    let package = backup::recovery::snapshot(&mut db, &witness, &out, "base").unwrap();
    let before = fs::read(package.join("snapshot.sqlite")).unwrap();
    let packaged_schema = schema(&Connection::open(package.join("snapshot.sqlite")).unwrap());
    assert_eq!(packaged_schema, schema_at(11));
    for name in ADDED_AFTER_11 {
        assert!(!packaged_schema.iter().any(|o| o.1 == name), "{name}");
    }
    let applied = usize::try_from(migrations::LATEST - 11).unwrap();
    assert_eq!(migrations::migrate(&mut db).unwrap(), applied);
    witness
        .issue(&mut db, |tx| {
            tx.execute("DELETE FROM points WHERE ts_ms=1", [])?;
            tx.execute("INSERT INTO deleted_keys VALUES ('import',1,'gpx')", [])?;
            tx.execute(
                "UPDATE points SET break_before=1, keep=1 WHERE ts_ms=10",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    // Historical input, no longer admitted: its UTC year is zero although its local year is 0001,
    // so ingest now refuses it (`geo::is_before_first_date`). The parser still reads it, and a
    // history an older hub stored must still replay.
    let (later_timestamp, later_offset) = parse_timestamp("0001-01-01T00:00:00+14:00").unwrap();
    let mut later = point(later_timestamp);
    later.utc_offset_min = later_offset;
    witness
        .issue(&mut db, |tx| {
            insert_point(tx, &later).unwrap();
            tx.execute("INSERT INTO watch_privacy_gap VALUES ('watch-a',2)", [])?;
            Ok(())
        })
        .unwrap();
    let (head, journal) = witness.proof(&mut db).unwrap();
    let journal_before = fs::read(journal_dir.join("journal.json")).unwrap();
    let chain = recovery::verify_journal(Some(&head), Some(&journal)).unwrap();
    let hashes: Vec<_> = chain
        .records
        .iter()
        .filter(|r| matches!(r.state, recovery::RecordState::Committed))
        .map(recovery::record_hash)
        .collect();
    let changes = vec![
        Revision {
            committed_hash: hashes[2].clone(),
            effects: Effects::Deletion {
                removals: vec![Removal::Exact {
                    key: key(1),
                    expected_import_run: Some("run-1".into()),
                }],
                suppress: vec![key(1)],
                flags: vec![FlagChange {
                    key: key(10),
                    old_break: false,
                    old_keep: false,
                    new_break: true,
                    new_keep: true,
                }],
                purged_runs: Vec::new(),
            },
        },
        Revision {
            committed_hash: hashes[3].clone(),
            effects: Effects::Input {
                points: vec![later],
                flags: vec![],
                watch_privacy_gaps: vec![WatchPrivacyGap {
                    device_id: "watch-a".into(),
                    after_ms: 2,
                }],
            },
        },
    ];
    assert!(replay::stage(&package, &head, &journal, &changes[..1], &out, "gap").is_err());
    let mut wrong_run = changes.clone();
    if let Effects::Deletion { removals, .. } = &mut wrong_run[0].effects {
        *removals = vec![Removal::ImportRun {
            key: key(1),
            run: "other-run".into(),
        }];
    }
    assert!(replay::stage(&package, &head, &journal, &wrong_run, &out, "wrong-run").is_err());
    let mut revived = changes.clone();
    if let Effects::Input { points, .. } = &mut revived[1].effects {
        *points = vec![point(1)];
    }
    assert!(replay::stage(&package, &head, &journal, &revived, &out, "revived").is_err());
    let mut overflow = changes.clone();
    if let Effects::Input { points, .. } = &mut overflow[1].effects {
        points[0].ts_ms = i64::MAX;
    }
    assert!(replay::stage(&package, &head, &journal, &overflow, &out, "overflow").is_err());
    let mut bad = changes.clone();
    if let Effects::Input { points, .. } = &mut bad[1].effects {
        points[0].ts_ms = 3;
    }
    assert_eq!(
        replay::stage(&package, &head, &journal, &bad, &out, "retry").unwrap_err(),
        "replayed digest mismatch"
    );
    assert!(!out.join("retry").exists());
    let staged = replay::stage(&package, &head, &journal, &changes, &out, "retry").unwrap();
    assert!(replay::stage(&package, &head, &journal, &changes, &out, "retry").is_err());
    let mut copy = Connection::open(staged.join("staged.sqlite")).unwrap();
    recovery::admit(&mut copy, Some(&head), Some(&journal)).unwrap();
    assert_eq!(
        copy.query_row(
            "SELECT t_ms FROM watch_privacy_gap WHERE device_id='watch-a'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        2
    );
    assert_eq!(migrations::version(&copy).unwrap(), migrations::LATEST);
    let staged_schema = schema(&copy);
    assert_eq!(staged_schema, schema_at(migrations::LATEST));
    for name in ADDED_AFTER_11 {
        assert!(staged_schema.iter().any(|o| o.1 == name), "{name}");
    }
    assert_eq!(seeded_rows(&copy), [0; 11]);
    assert_eq!(
        copy.query_row("SELECT sum(point_count) FROM day_index", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        2
    );
    assert!(
        !hub::store::tiles::day_boxes(&copy, "1970-01-01")
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        copy.query_row(
            "SELECT day FROM points WHERE ts_ms=?1",
            [later_timestamp],
            |r| { r.get::<_, String>(0) }
        )
        .unwrap(),
        "0001-01-01"
    );
    assert_eq!(
        copy.query_row("SELECT count(*) FROM deleted_keys", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert!(
        copy.query_row(
            "SELECT break_before AND keep FROM points WHERE ts_ms=10",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap()
    );
    assert_eq!(fs::read(package.join("snapshot.sqlite")).unwrap(), before);
    assert_eq!(
        fs::read(journal_dir.join("journal.json")).unwrap(),
        journal_before
    );
}

/// The upgrade of an older package empties some caches by itself. A package at the current schema
/// runs no migration, so here only the stage's own purge can remove them.
#[test]
fn replay_removes_every_cache_of_a_current_package() {
    let root = Temp(std::env::temp_dir().join(format!(
        "trackex-cache-replay-{}",
        hub::auth::token::new_uuid()
    )));
    let (mut db, witness, _, out, deltas, _) = packaged(&root, &[point(1), point(10)]);
    seed_caches(&db);
    let package = backup::recovery::snapshot(&mut db, &witness, &out, "cached").unwrap();
    let base = Connection::open(package.join("snapshot.sqlite")).unwrap();
    assert_eq!(migrations::version(&base).unwrap(), migrations::LATEST);
    assert_eq!(
        seeded_rows(&base),
        [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1],
        "the control"
    );
    drop(base);
    let (head, journal) = witness.proof(&mut db).unwrap();
    let staged = replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "good").unwrap();
    let copy = Connection::open(staged.join("staged.sqlite")).unwrap();
    assert_eq!(seeded_rows(&copy), [0; 11]);
    assert_eq!(
        copy.query_row("SELECT sum(point_count) FROM day_index", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        2
    );
}

#[test]
fn witnessed_replay_consumes_writer_receipts_and_private_deltas() {
    use hub::api::{delete::Circle, delete_keys::KeySet};
    let root = Temp(std::env::temp_dir().join(format!(
        "trackex-witness-replay-{}",
        hub::auth::token::new_uuid()
    )));
    fs::create_dir(&root.0).unwrap();
    let root_path = fs::canonicalize(&root.0).unwrap();
    let (authority, journal_dir, out, deltas) = (
        root_path.join("authority"),
        root_path.join("journal"),
        root_path.join("out"),
        root_path.join("deltas"),
    );
    for dir in [&authority, &journal_dir, &out, &deltas] {
        fs::create_dir(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut db = Connection::open(journal_dir.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut witness = Witness::lock(&authority, &journal_dir, &db).unwrap();
    witness.enrol_fresh(&mut db, true).unwrap();
    witness
        .issue(&mut db, |tx| {
            insert_point(tx, &point(1)).unwrap();
            insert_point(tx, &point(2)).unwrap();
            Ok(())
        })
        .unwrap();
    let package = backup::recovery::snapshot(&mut db, &witness, &out, "base").unwrap();
    let original = fs::read(package.join("snapshot.sqlite")).unwrap();
    witness
        .import_undo(
            &mut db,
            "undo-1",
            &KeySet {
                source: Source::Gpx,
                run: "run-1".into(),
                ts_ms: vec![1, 5],
            },
        )
        .unwrap();
    let mut later = point(86_400_001);
    later.device_id = "phone".into();
    later.source = Source::Phone;
    later.import_run = None;
    let receipt = witness
        .accept_input(&mut db, &deltas, "input-1", &[later])
        .unwrap();
    witness.delete_day(&mut db, "day-1", "1970-01-01").unwrap();
    witness
        .delete_area(
            &mut db,
            "area-1",
            &Circle {
                lat: 1.,
                lon: 2.,
                radius_m: 100.,
            },
        )
        .unwrap();
    let mut survived = point(3);
    survived.device_id = "watch".into();
    survived.source = Source::Watch;
    survived.import_run = None;
    let mut duplicate = survived.clone();
    duplicate.break_before = true;
    witness
        .accept_input(&mut db, &deltas, "input-2", &[survived, duplicate])
        .unwrap();
    let (head, journal) = witness.proof(&mut db).unwrap();
    let delta_path = deltas.join(&receipt.delta_digest);
    let delta = fs::read(&delta_path).unwrap();
    fs::remove_file(&delta_path).unwrap();
    assert!(replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "missing").is_err());
    fs::write(&delta_path, b"incorrect proof").unwrap();
    fs::set_permissions(&delta_path, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "bad").is_err());
    assert!(!out.join("bad").exists());
    fs::write(&delta_path, delta).unwrap();
    let staged = replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "good").unwrap();
    let mut copy = Connection::open(staged.join("staged.sqlite")).unwrap();
    recovery::admit(&mut copy, Some(&head), Some(&journal)).unwrap();
    assert!(
        copy.query_row(
            "SELECT break_before FROM points WHERE device_id='watch' AND ts_ms=3",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap()
    );
    assert_eq!(fs::read(package.join("snapshot.sqlite")).unwrap(), original);
    drop(copy);

    let ticket = witness
        .prepare_activation(&mut db, &staged.join("staged.sqlite"))
        .unwrap();
    db = witness.publish_activation(db, ticket).unwrap();
    let mut after_activation = point(172_800_001);
    after_activation.device_id = "phone".into();
    after_activation.source = Source::Phone;
    after_activation.import_run = None;
    witness
        .accept_input(&mut db, &deltas, "input-3", &[after_activation])
        .unwrap();
    let (active_head, active_journal) = witness.proof(&mut db).unwrap();
    assert_eq!(active_head.generation, head.generation + 1);
    let restaged = replay::stage_witnessed(
        &package,
        &active_head,
        &active_journal,
        &deltas,
        &out,
        "after-activation",
    )
    .unwrap();
    let mut restaged_db = Connection::open(restaged.join("staged.sqlite")).unwrap();
    recovery::admit(&mut restaged_db, Some(&active_head), Some(&active_journal)).unwrap();
    assert_eq!(fs::read(package.join("snapshot.sqlite")).unwrap(), original);

    witness.issue(&mut db, |_| Ok(())).unwrap();
    let (generic_head, generic_journal) = witness.proof(&mut db).unwrap();
    assert!(
        replay::stage_witnessed(
            &package,
            &generic_head,
            &generic_journal,
            &deltas,
            &out,
            "generic"
        )
        .is_err()
    );
    assert!(!out.join("generic").exists());
    assert!(
        replay::stage_witnessed(
            &package,
            &head,
            &generic_journal,
            &deltas,
            &out,
            "wrong-head"
        )
        .is_err()
    );
}

/// Issue #270 under managed recovery: an area purge records the time span of each removed run
/// (`purged_run`), and replay applies receipts rather than the purge, so the area receipt carries
/// those runs. A hub restored from a snapshot taken before the purge must still break an edge
/// between two late Watch fixes that lie outside the circle but inside the purged run (the
/// tombstones lie outside the pair, so only the run can break it).
#[test]
fn witnessed_replay_keeps_purged_runs_of_an_area_receipt() {
    use hub::{
        api::delete::Circle,
        geo::day::{cached_lines, rebuild_day},
    };
    let root = Temp(std::env::temp_dir().join(format!(
        "trackex-purged-replay-{}",
        hub::auth::token::new_uuid()
    )));
    fs::create_dir(&root.0).unwrap();
    let root_path = fs::canonicalize(&root.0).unwrap();
    let (authority, journal_dir, out, deltas) = (
        root_path.join("authority"),
        root_path.join("journal"),
        root_path.join("out"),
        root_path.join("deltas"),
    );
    for dir in [&authority, &journal_dir, &out, &deltas] {
        fs::create_dir(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    const T0: i64 = 1_781_479_800_000;
    // Metres east of (50, 10) along the parallel; the circle is centred on x = 0.
    let lon = |x: f64| 10.0 + (x / (6_371_008.8 * 50f64.to_radians().cos())).to_degrees();
    let watch = |ts_ms: i64, x: f64| NewPoint {
        device_id: "watch-a".into(),
        ts_ms,
        lat: 50.0,
        lon: lon(x),
        horizontal_accuracy: 5.,
        speed: 3.,
        course: -1.,
        source: Source::Watch,
        import_run: None,
        ..point(0)
    };
    let mut db = Connection::open(journal_dir.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut witness = Witness::lock(&authority, &journal_dir, &db).unwrap();
    witness.enrol_fresh(&mut db, true).unwrap();
    witness
        .accept_input(
            &mut db,
            &deltas,
            "input-1",
            &[
                watch(T0, -300.),
                watch(T0 + 10_000, -20.),
                watch(T0 + 12_000, 20.),
                watch(T0 + 20_000, 300.),
            ],
        )
        .unwrap();
    let package = backup::recovery::snapshot(&mut db, &witness, &out, "base").unwrap();
    let circle = Circle {
        lat: 50.0,
        lon: 10.0,
        radius_m: 100.,
    };
    let receipt = witness.delete_area(&mut db, "area-1", &circle).unwrap();
    assert_eq!(receipt.removed.len(), 2);
    let runs = |conn: &Connection| -> Vec<(String, i64, i64)> {
        conn.prepare("SELECT device_id, from_ms, to_ms FROM purged_run ORDER BY 1, 2, 3")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    let expected = vec![("watch-a".to_owned(), T0 + 10_000, T0 + 12_000)];
    assert_eq!(runs(&db), expected);
    let (head, journal) = witness.proof(&mut db).unwrap();
    let staged = replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "good").unwrap();
    let mut copy = Connection::open(staged.join("staged.sqlite")).unwrap();
    recovery::admit(&mut copy, Some(&head), Some(&journal)).unwrap();
    assert_eq!(runs(&copy), expected);
    drop(copy);

    let ticket = witness
        .prepare_activation(&mut db, &staged.join("staged.sqlite"))
        .unwrap();
    db = witness.publish_activation(db, ticket).unwrap();
    assert_eq!(runs(&db), expected);
    witness
        .accept_input(
            &mut db,
            &deltas,
            "input-2",
            &[watch(T0 + 11_000, -150.), watch(T0 + 11_500, 150.)],
        )
        .unwrap();
    let day = hub::store::points::day_key(T0, 0);
    rebuild_day(&db, &day).unwrap();
    for level in 0..4u8 {
        let (lines, _) = cached_lines(&db, &day, level).unwrap();
        for line in lines {
            for edge in line.coordinates.windows(2) {
                assert!(
                    (edge[0][0] - 10.0).signum() == (edge[1][0] - 10.0).signum(),
                    "level {level}: an edge crosses the purged circle: {edge:?}"
                );
            }
        }
    }
}

/// An enrolled history whose first revision is `points`, with a package taken after it. Returns
/// the database, its witness, and the journal, output, deltas and package paths.
fn packaged(
    root: &Temp,
    points: &[NewPoint],
) -> (Connection, Witness, PathBuf, PathBuf, PathBuf, PathBuf) {
    fs::create_dir(&root.0).unwrap();
    let root_path = fs::canonicalize(&root.0).unwrap();
    let (authority, journal_dir, out, deltas) = (
        root_path.join("authority"),
        root_path.join("journal"),
        root_path.join("out"),
        root_path.join("deltas"),
    );
    for dir in [&authority, &journal_dir, &out, &deltas] {
        fs::create_dir(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut db = Connection::open(journal_dir.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut witness = Witness::lock(&authority, &journal_dir, &db).unwrap();
    witness.enrol_fresh(&mut db, true).unwrap();
    witness
        .accept_input(&mut db, &deltas, "input-1", points)
        .unwrap();
    let package = backup::recovery::snapshot(&mut db, &witness, &out, "base").unwrap();
    (db, witness, journal_dir, out, deltas, package)
}

/// Ingest accepts any device ID of up to 128 characters, or none, so an area receipt can
/// record a purged run under one that is not a token. It must replay.
#[test]
fn witnessed_replay_accepts_every_device_id_ingest_accepts() {
    use hub::api::delete::Circle;
    let root = Temp(std::env::temp_dir().join(format!(
        "trackex-device-replay-{}",
        hub::auth::token::new_uuid()
    )));
    let overland = |device: &str, ts_ms: i64| NewPoint {
        device_id: device.into(),
        ts_ms,
        source: Source::Overland,
        import_run: None,
        ..point(0)
    };
    let (mut db, mut witness, _, out, deltas, package) = packaged(
        &root,
        &[
            overland("", 1_000),
            overland("", 2_000),
            overland("my_phone", 1_000),
            overland("my_phone", 2_000),
        ],
    );
    let circle = Circle {
        lat: 1.,
        lon: 2.,
        radius_m: 100.,
    };
    let receipt = witness.delete_area(&mut db, "area-1", &circle).unwrap();
    let mut devices: Vec<_> = receipt
        .purged_runs
        .iter()
        .map(|run| run.device_id.as_str())
        .collect();
    devices.sort_unstable();
    assert_eq!(devices, ["", "my_phone"]);
    let (head, journal) = witness.proof(&mut db).unwrap();
    let staged = replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "good").unwrap();
    let mut copy = Connection::open(staged.join("staged.sqlite")).unwrap();
    recovery::admit(&mut copy, Some(&head), Some(&journal)).unwrap();
}

/// Replaying a deletion must not leave the deleted coordinates in the free space of the
/// staged image, nor of the database it is activated as.
#[test]
fn a_restored_database_file_holds_no_deleted_coordinate() {
    let root = Temp(std::env::temp_dir().join(format!(
        "trackex-scrub-replay-{}",
        hub::auth::token::new_uuid()
    )));
    const LAT: f64 = 1.234_567_891;
    let phone = |ts_ms: i64, lat: f64| NewPoint {
        device_id: "phone".into(),
        ts_ms,
        lat,
        source: Source::Phone,
        import_run: None,
        ..point(0)
    };
    // One day to delete, and one that stays.
    let mut points: Vec<_> = (0..50).map(|i| phone(i * 60_000, LAT)).collect();
    points.push(phone(86_400_001, 3.5));
    let (mut db, mut witness, journal_dir, out, deltas, package) = packaged(&root, &points);
    witness.delete_day(&mut db, "day-1", "1970-01-01").unwrap();
    let (head, journal) = witness.proof(&mut db).unwrap();
    // SQLite stores a REAL as its eight big-endian bytes.
    let holds = |path: PathBuf| {
        fs::read(path)
            .unwrap()
            .windows(8)
            .any(|bytes| bytes == LAT.to_be_bytes())
    };
    assert!(holds(package.join("snapshot.sqlite")), "the control");
    let staged = replay::stage_witnessed(&package, &head, &journal, &deltas, &out, "good")
        .unwrap()
        .join("staged.sqlite");
    assert!(!holds(staged.clone()), "staged");

    let ticket = witness.prepare_activation(&mut db, &staged).unwrap();
    db = witness.publish_activation(db, ticket).unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM points", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    drop(db);
    assert!(!holds(journal_dir.join("db.sqlite")), "activated");
}
