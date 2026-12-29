//! Store schema and migration tests.

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use hub::store;
use rusqlite::{Connection, types::Value};
use store::points::{Event, NewPoint, Source, day_key, insert_point};
use store::{Store, StoreError, geometry, invitations, migrations};

/// A database file under the routed temporary directory, removed with its WAL files on drop.
struct TempDb(PathBuf);

impl TempDb {
    fn new(tag: &str) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = format!("trackex-store-{tag}-{}-{n}.sqlite", std::process::id());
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

fn schema(conn: &Connection) -> Vec<String> {
    let mut stmt = conn
        .prepare("SELECT type || ' ' || name || ': ' || coalesce(sql, '') FROM sqlite_master ORDER BY type, name")
        .unwrap();
    stmt.query_map([], |row| row.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn columns(conn: &Connection, table: &str) -> Vec<String> {
    let mut stmt = conn
        .prepare(&format!(
            "SELECT name FROM pragma_table_info('{table}') ORDER BY cid"
        ))
        .unwrap();
    stmt.query_map([], |row| row.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

fn point(ts_ms: i64) -> NewPoint {
    NewPoint {
        device_id: "fixture-phone".to_owned(),
        ts_ms,
        utc_offset_min: 60,
        lat: 50.0,
        lon: 10.0,
        altitude: Some(200.0),
        horizontal_accuracy: 5.0,
        speed: 5.0,
        course: 90.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

#[test]
fn store_migrates_an_empty_database_in_wal_mode() {
    let db = TempDb::new("empty");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert_eq!(migrations::version(conn).unwrap(), migrations::LATEST);
    let mode: String = conn
        .pragma_query_value(None, "journal_mode", |row| row.get(0))
        .unwrap();
    assert_eq!(mode, "wal");
    // 2 is FULL: an acknowledged batch or deletion survives a crash of the host.
    let synchronous: i64 = conn
        .pragma_query_value(None, "synchronous", |row| row.get(0))
        .unwrap();
    assert_eq!(synchronous, 2);
    // On macOS that needs the drive's cache flushed too.
    for conn in [conn, &hub::store::open_for_scrub(&db.0).unwrap()] {
        for pragma in ["fullfsync", "checkpoint_fullfsync"] {
            let on: i64 = conn
                .pragma_query_value(None, pragma, |row| row.get(0))
                .unwrap();
            assert_eq!(on, 1, "{pragma}");
        }
    }
    for table in [
        "points",
        "deleted_keys",
        "devices",
        "invitations",
        "day_geometry",
        "day_index",
        "day_summary",
        "day_bounds",
        "tiles",
        "day_line_boxes",
    ] {
        assert!(!columns(conn, table).is_empty(), "missing table {table}");
    }
}

/// A directory this test run made and alone removes.
#[cfg(unix)]
struct Scratch(PathBuf);

#[cfg(unix)]
impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!(
            "trackex-store-scratch-{}",
            hub::auth::token::new_uuid()
        ));
        // Fails if anything is there already, so the drop removes only what this made.
        std::fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}

#[cfg(unix)]
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// F-199: SQLite would follow the link and create its target with the umask's mode.
#[cfg(unix)]
#[test]
fn store_refuses_a_link_to_a_missing_database() {
    let scratch = Scratch::new();
    let unrelated = scratch.0.join("target.sqlite");
    let bytes = b"unrelated synthetic bytes\0\xff";
    std::fs::write(&unrelated, bytes).unwrap();
    for _ in 0..2 {
        let run = hub::auth::token::new_uuid();
        let link = scratch.0.join(format!("link-{run}.sqlite"));
        let target = scratch.0.join(format!("missing-{run}.sqlite"));
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let error = Store::open(&link)
            .err()
            .expect("a dangling link was opened");
        assert!(error.to_string().contains("symbolic link"), "{error}");
        assert!(!target.exists());
        assert_eq!(std::fs::read(&unrelated).unwrap(), bytes);
    }
}

#[test]
fn store_rerunning_migrations_is_a_no_op() {
    let db = TempDb::new("rerun");
    let mut conn = Connection::open(&db.0).unwrap();
    assert_eq!(
        migrations::migrate(&mut conn).unwrap(),
        migrations::MIGRATIONS.len()
    );
    let before = schema(&conn);
    assert_eq!(migrations::migrate(&mut conn).unwrap(), 0);
    assert_eq!(schema(&conn), before);
    assert_eq!(migrations::version(&conn).unwrap(), migrations::LATEST);
    drop(conn);

    // Reopening through the store applies nothing either.
    let store = Store::open(&db.0).unwrap();
    assert_eq!(schema(store.conn()), before);
    assert_eq!(
        migrations::version(store.conn()).unwrap(),
        migrations::LATEST
    );
}

#[test]
fn store_concurrent_migrations_apply_each_step_once() {
    // Several processes starting together: every opener succeeds and the steps run once in total.
    for round in 0..8 {
        let db = TempDb::new(&format!("race{round}"));
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(4));
        let threads: Vec<_> = (0..4)
            .map(|_| {
                let path = db.0.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    let mut conn = Connection::open(&path).unwrap();
                    conn.busy_timeout(std::time::Duration::from_secs(10))
                        .unwrap();
                    barrier.wait();
                    migrations::migrate(&mut conn)
                })
            })
            .collect();
        let applied: usize = threads
            .into_iter()
            .map(|t| t.join().unwrap().expect("a concurrent migrate failed"))
            .sum();
        assert_eq!(applied, migrations::MIGRATIONS.len());
        let conn = Connection::open(&db.0).unwrap();
        assert_eq!(migrations::version(&conn).unwrap(), migrations::LATEST);
    }
}

#[test]
fn store_refuses_a_newer_schema() {
    let db = TempDb::new("newer");
    {
        let conn = Connection::open(&db.0).unwrap();
        conn.pragma_update(None, "user_version", migrations::LATEST + 1)
            .unwrap();
    }
    match Store::open(&db.0) {
        Err(StoreError::NewerSchema { found, supported }) => {
            assert_eq!(
                (found, supported),
                (migrations::LATEST + 1, migrations::LATEST)
            );
        }
        other => panic!("expected NewerSchema, got {:?}", other.err()),
    }
}

#[test]
fn store_points_have_interface_1_fields_and_a_day_key() {
    let db = TempDb::new("columns");
    let store = Store::open(&db.0).unwrap();
    let cols = columns(store.conn(), "points");
    for col in [
        "device_id",
        "ts_ms",
        "utc_offset_min",
        "day",
        "lat",
        "lon",
        "altitude",
        "horizontal_accuracy",
        "speed",
        "course",
        "source",
        "event",
        "synthetic",
        "break_before",
        "keep",
    ] {
        assert!(
            cols.iter().any(|c| c == col),
            "points lacks {col}: {cols:?}"
        );
    }
}

#[test]
fn store_duplicate_key_insert_changes_no_row() {
    let db = TempDb::new("dup");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    let first = NewPoint {
        event: Some(Event::Arrived),
        break_before: true,
        keep: true,
        import_run: None,
        ..point(1_781_420_570_000)
    };
    assert!(insert_point(conn, &first).unwrap());
    let stored = |conn: &Connection| -> (f64, f64, Option<String>, bool, bool, String) {
        conn.query_row(
            "SELECT lat, lon, event, break_before, keep, day FROM points",
            [],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                ))
            },
        )
        .unwrap()
    };
    let before = stored(conn);
    assert_eq!(
        before,
        (
            50.0,
            10.0,
            Some("arrived".to_owned()),
            true,
            true,
            "2026-06-14".to_owned()
        )
    );

    // Same key, different payload: ignored, the first write wins.
    let second = NewPoint {
        lat: 51.0,
        lon: 11.0,
        event: None,
        break_before: false,
        keep: false,
        import_run: None,
        ..first.clone()
    };
    assert!(!insert_point(conn, &second).unwrap());
    assert_eq!(store::points::count(conn).unwrap(), 1);
    assert_eq!(stored(conn), before);

    // Another source or device is another key.
    assert!(
        insert_point(
            conn,
            &NewPoint {
                source: Source::Watch,
                ..first.clone()
            }
        )
        .unwrap()
    );
    assert!(
        insert_point(
            conn,
            &NewPoint {
                device_id: "other".to_owned(),
                ..first
            }
        )
        .unwrap()
    );
    assert_eq!(store::points::count(conn).unwrap(), 3);
}

#[test]
fn store_rejects_out_of_contract_points() {
    let db = TempDb::new("checks");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    for bad in [
        NewPoint {
            lat: 90.5,
            ..point(1)
        },
        NewPoint {
            lon: -180.5,
            ..point(2)
        },
        NewPoint {
            utc_offset_min: 841,
            ..point(3)
        },
        NewPoint {
            course: 360.0,
            ..point(4)
        },
        NewPoint {
            speed: -2.0,
            ..point(5)
        },
    ] {
        assert!(insert_point(conn, &bad).is_err(), "accepted {bad:?}");
    }
    assert_eq!(store::points::count(conn).unwrap(), 0);
}

#[test]
fn store_day_key_uses_the_points_own_offset() {
    // 2026-06-14T23:30:00Z
    let ts = 1_781_479_800_000;
    assert_eq!(day_key(ts, 0), "2026-06-14");
    assert_eq!(day_key(ts, 60), "2026-06-15");
    assert_eq!(day_key(ts, -840), "2026-06-14");
    assert_eq!(day_key(0, -1), "1969-12-31");
    assert_eq!(day_key(0, 0), "1970-01-01");
    // Leap day: 2024-02-29T12:00:00Z
    assert_eq!(day_key(1_709_208_000_000, 0), "2024-02-29");
}

#[test]
fn store_deleted_keys_have_no_coordinate_column() {
    let db = TempDb::new("deleted");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert_eq!(
        columns(conn, "deleted_keys"),
        ["device_id", "ts_ms", "source"]
    );
    conn.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('d', 1, 'phone')",
        [],
    )
    .unwrap();
    let dup = conn.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('d', 1, 'phone')",
        [],
    );
    assert!(dup.is_err(), "deleted key stored twice");
    let with_coordinates = conn.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source, lat) VALUES ('d', 2, 'phone', 1.0)",
        [],
    );
    assert!(with_coordinates.is_err());
}

#[test]
fn store_devices_keep_only_a_bearer_hash() {
    let db = TempDb::new("devices");
    let store = Store::open(&db.0).unwrap();
    let cols = columns(store.conn(), "devices");
    for col in ["bearer_hash", "created_ms", "revoked_ms"] {
        assert!(
            cols.iter().any(|c| c == col),
            "devices lacks {col}: {cols:?}"
        );
    }
    assert!(
        !cols.iter().any(|c| c == "token" || c == "bearer"),
        "{cols:?}"
    );
}

#[test]
fn store_invitations_are_single_use() {
    let db = TempDb::new("invites");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    invitations::insert_invitation(conn, b"code-hash", 1_000, 10_000).unwrap();
    invitations::insert_invitation(conn, b"expired", 1_000, 2_000).unwrap();

    assert!(invitations::redeem_invitation(conn, b"code-hash", 5_000).unwrap());
    assert!(!invitations::redeem_invitation(conn, b"code-hash", 6_000).unwrap());
    assert!(!invitations::redeem_invitation(conn, b"expired", 2_000).unwrap());
    assert!(!invitations::redeem_invitation(conn, b"unknown", 5_000).unwrap());

    let used: i64 = conn
        .query_row(
            "SELECT used_ms FROM invitations WHERE code_hash = ?1",
            [b"code-hash".as_slice()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(used, 5_000, "a second redemption must not move used_ms");
    // The trigger refuses any direct reuse as well.
    let reuse = conn.execute(
        "UPDATE invitations SET used_ms = 7000 WHERE code_hash = ?1",
        [b"code-hash".as_slice()],
    );
    assert!(reuse.is_err());
}

#[test]
fn store_geometry_is_per_day_and_level() {
    let db = TempDb::new("geometry");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    geometry::put(conn, "2026-06-14", 0, "{\"a\":0}", 10).unwrap();
    geometry::put(conn, "2026-06-14", 3, "{\"a\":3}", 4).unwrap();
    geometry::put(conn, "2026-06-14", 3, "{\"b\":3}", 3).unwrap();
    assert_eq!(
        geometry::get(conn, "2026-06-14", 3).unwrap(),
        Some(("{\"b\":3}".to_owned(), 3))
    );
    assert_eq!(geometry::get(conn, "2026-06-15", 0).unwrap(), None);
    assert!(geometry::put(conn, "2026-06-14", 4, "{}", 0).is_err());
    assert_eq!(geometry::clear_day(conn, "2026-06-14").unwrap(), 2);
    assert_eq!(geometry::get(conn, "2026-06-14", 0).unwrap(), None);
}

/// `(day, point_count)` rows.
type DayCounts = Vec<(String, i64)>;

/// `day_index` as `(day, point_count)`, and the same counted from the points.
fn day_counts(conn: &Connection) -> (DayCounts, DayCounts) {
    let rows = |sql: &str| -> DayCounts {
        let mut stmt = conn.prepare(sql).unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    (
        rows("SELECT day, point_count FROM day_index WHERE point_count > 0 ORDER BY day"),
        rows("SELECT day, count(*) FROM points GROUP BY day ORDER BY day"),
    )
}

fn generation(conn: &Connection, day: &str) -> i64 {
    conn.query_row(
        "SELECT generation FROM day_index WHERE day = ?1",
        [day],
        |r| r.get(0),
    )
    .unwrap()
}

#[test]
fn store_day_index_follows_every_point_change() {
    let db = TempDb::new("day-index");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    // 2026-06-14 09:00 local and the next day.
    let (d1, d2) = (1_781_420_400_000, 1_781_506_800_000);
    for t in [d1, d1 + 5000, d2] {
        assert!(insert_point(conn, &point(t)).unwrap());
    }
    let (index, counted) = day_counts(conn);
    assert_eq!(index, counted);
    assert_eq!(
        index,
        vec![("2026-06-14".to_owned(), 2), ("2026-06-15".to_owned(), 1)]
    );

    // A duplicate key adds no row and leaves the generation alone.
    let g = generation(conn, "2026-06-14");
    assert!(!insert_point(conn, &point(d1)).unwrap());
    assert_eq!(generation(conn, "2026-06-14"), g);

    // A flag update raises the generation; moving a point moves its count.
    conn.execute("UPDATE points SET keep = 1 WHERE ts_ms = ?1", [d1])
        .unwrap();
    assert!(generation(conn, "2026-06-14") > g);
    conn.execute(
        "UPDATE points SET day = '2026-06-15' WHERE ts_ms = ?1",
        [d1 + 5000],
    )
    .unwrap();
    let (index, counted) = day_counts(conn);
    assert_eq!(index, counted);

    // Emptying a day keeps its row at count 0 with a higher generation, so a later point on that
    // day never repeats an earlier generation.
    let g = generation(conn, "2026-06-15");
    conn.execute("DELETE FROM points WHERE day = '2026-06-15'", [])
        .unwrap();
    assert_eq!(day_counts(conn).0, vec![("2026-06-14".to_owned(), 1)]);
    assert!(generation(conn, "2026-06-15") > g);
    let g = generation(conn, "2026-06-15");
    assert!(insert_point(conn, &point(d2)).unwrap());
    assert!(generation(conn, "2026-06-15") > g);
    let (index, counted) = day_counts(conn);
    assert_eq!(index, counted);
}

#[test]
fn store_migration_3_indexes_the_days_already_stored() {
    let db = TempDb::new("migrate-3");
    {
        let conn = Connection::open(&db.0).unwrap();
        for (i, sql) in migrations::MIGRATIONS[..2].iter().enumerate() {
            conn.execute_batch(sql).unwrap();
            conn.pragma_update(None, "user_version", i as i64 + 1)
                .unwrap();
        }
        for t in [1_781_420_400_000, 1_781_420_405_000, 1_781_506_800_000] {
            // Raw insert: this database has no `import_run` column yet (migration 5).
            conn.execute(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                     horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('dev', ?1, 0, ?2, 50.0, 10.0, 5.0, 1.0, -1.0, 'phone', 0, 0, 0)",
                rusqlite::params![t, store::points::day_key(t, 0)],
            )
            .unwrap();
        }
    }
    let store = Store::open(&db.0).unwrap();
    let (index, counted) = day_counts(store.conn());
    assert_eq!(index, counted);
    assert_eq!(index.len(), 2);
}

/// Migration 5 drops every cached line and makes every stored day summary stale once, so nothing
/// cached before breaks across tombstones were derived survives the upgrade (DEC-060).
#[test]
fn store_migration_5_clears_cached_geometry_and_raises_generations() {
    let db = TempDb::new("migrate-5");
    let day = "2026-06-14";
    let before = {
        let conn = Connection::open(&db.0).unwrap();
        for (i, sql) in migrations::MIGRATIONS[..4].iter().enumerate() {
            conn.execute_batch(sql).unwrap();
            conn.pragma_update(None, "user_version", i as i64 + 1)
                .unwrap();
        }
        for t in [1_781_420_400_000_i64, 1_781_420_405_000] {
            // Raw insert: this database has no `import_run` column yet.
            conn.execute(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                     horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('dev', ?1, 60, ?2, 50.0, 10.0, 5.0, 1.0, -1.0, 'phone', 0, 0, 0)",
                rusqlite::params![t, day_key(t, 60)],
            )
            .unwrap();
        }
        geometry::put(&conn, day, 0, "{}", 2).unwrap();
        generation(&conn, day)
    };
    // Apply migration 5 on its own: opening the store would run 0007 too, whose own cache purge
    // would clear the geometry even if 0005 did not.
    let conn = Connection::open(&db.0).unwrap();
    assert_eq!(geometry::get(&conn, day, 0).unwrap().unwrap().0, "{}");
    conn.execute_batch(migrations::MIGRATIONS[4]).unwrap();
    conn.pragma_update(None, "user_version", 5).unwrap();
    assert_eq!(geometry::get(&conn, day, 0).unwrap(), None);
    assert_eq!(generation(&conn, day), before + 1);
    drop(conn);

    // And the whole upgrade still lands on the latest schema with the cache empty.
    let store = Store::open(&db.0).unwrap();
    assert_eq!(geometry::get(store.conn(), day, 0).unwrap(), None);
}

fn plan(conn: &Connection, sql: &str, params: impl rusqlite::Params) -> String {
    let mut stmt = conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
    stmt.query_map(params, |r| r.get::<_, String>(3))
        .unwrap()
        .map(Result::unwrap)
        .collect::<Vec<_>>()
        .join("; ")
}

#[test]
fn store_history_queries_use_their_indexes() {
    let db = TempDb::new("plans");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert_eq!(
        geometry::lower_bound("2020-01-01", None),
        (">=", "2020-01-01")
    );
    assert_eq!(
        geometry::lower_bound("2020-01-01", Some("2019-12-31")),
        (">=", "2020-01-01")
    );
    assert_eq!(
        geometry::lower_bound("2020-01-01", Some("2021-03-04")),
        (">", "2021-03-04")
    );
    // EXPLAIN writes either lower bound as `day>?`.
    for op in [">", ">="] {
        let rows = plan(
            conn,
            &geometry::day_rows_sql(op),
            ("2020-01-01", "2029-12-31", 367),
        );
        assert!(
            rows.contains("SEARCH d USING PRIMARY KEY (day>? AND day<?)"),
            "{rows}"
        );
        assert!(
            rows.contains("SEARCH s USING PRIMARY KEY (day=?)"),
            "{rows}"
        );
        assert!(!rows.contains("points"), "{rows}");
        let next = plan(
            conn,
            &geometry::next_day_sql(op),
            ("2020-01-01", "2029-12-31"),
        );
        assert!(
            next.contains("SEARCH day_index USING PRIMARY KEY (day>? AND day<?)"),
            "{next}"
        );
        // The walk over a tracks page takes the days in key order, so nothing is sorted first.
        let tracks = plan(
            conn,
            &geometry::track_days_sql(op),
            ("2020-01-01", "2029-12-31", 2),
        );
        assert_eq!(
            tracks,
            "SEARCH d USING PRIMARY KEY (day>? AND day<?); \
             SEARCH g USING PRIMARY KEY (day=? AND level=?) LEFT-JOIN"
        );
    }
    let points = plan(conn, &geometry::day_points_sql(), ("2026-06-14", 5001, 0));
    assert!(
        points.contains("SEARCH points USING INDEX points_by_day (day=?)"),
        "{points}"
    );
    assert!(!points.contains("SCAN points"), "{points}");
    // A later page starts at its own place in the index, not at the start of the day.
    let later = plan(
        conn,
        &geometry::day_points_after_sql(),
        ("2026-06-14", 1_781_420_400_000_i64, 0, "dev", "phone", 5001),
    );
    assert!(
        later.contains("SEARCH points USING INDEX points_by_day (day=? AND ts_ms>?)"),
        "{later}"
    );
}

#[test]
fn store_import_run_column_is_null_or_one_to_64_characters() {
    let db = TempDb::new("import-run");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert!(columns(conn, "points").contains(&"import_run".to_owned()));
    let with = |ts_ms: i64, run: Option<String>| NewPoint {
        import_run: run,
        source: Source::Gpx,
        device_id: "import".to_owned(),
        ..point(ts_ms)
    };
    assert!(insert_point(conn, &with(1, None)).unwrap());
    assert!(insert_point(conn, &with(2, Some("a".repeat(64)))).unwrap());
    assert!(insert_point(conn, &with(3, Some(String::new()))).is_err());
    assert!(insert_point(conn, &with(4, Some("a".repeat(65)))).is_err());
    // The first write wins: a duplicate never changes the stored token.
    assert!(!insert_point(conn, &with(2, Some("b".to_owned()))).unwrap());
    let run: String = conn
        .query_row("SELECT import_run FROM points WHERE ts_ms = 2", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(run, "a".repeat(64));
}

/// Migration 6 on a version 5 database with rows: the backfilled boxes are the ones the deletion
/// paths take again, every point lies inside a box of its day, and cached geometry stays.
#[test]
fn store_migration_6_boxes_the_points_already_stored() {
    let db = TempDb::new("migrate-6");
    let points = [
        (1_781_420_400_000_i64, 50.0, 10.0),
        (1_781_420_405_000, 50.01, 10.2),
        (1_781_420_410_000, -33.9, -151.3),
        (1_781_506_800_000, 84.5, 179.9),
        (1_781_506_805_000, 0.0, 0.0),
    ];
    {
        let conn = Connection::open(&db.0).unwrap();
        for (i, sql) in migrations::MIGRATIONS[..5].iter().enumerate() {
            conn.execute_batch(sql).unwrap();
            conn.pragma_update(None, "user_version", i as i64 + 1)
                .unwrap();
        }
        for &(t, lat, lon) in &points {
            insert_point(
                &conn,
                &NewPoint {
                    lat,
                    lon,
                    ..point(t)
                },
            )
            .unwrap();
        }
        geometry::put(&conn, &day_key(points[0].0, 60), 0, "{}", 2).unwrap();
    }
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    let rows = |conn: &Connection| -> Vec<(i64, f64, f64, f64, f64, String)> {
        let mut stmt = conn
            .prepare(
                "SELECT id, min_lon, max_lon, min_lat, max_lat, day FROM day_bounds ORDER BY id",
            )
            .unwrap();
        stmt.query_map([], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
            ))
        })
        .unwrap()
        .map(Result::unwrap)
        .collect()
    };
    let migrated = rows(conn);
    assert_eq!(migrated.len(), 5, "one box per day and cell");
    for &(t, lat, lon) in &points {
        let day = day_key(t, 60);
        assert!(
            migrated.iter().any(|b| b.5 == day
                && b.1 <= lon
                && lon <= b.2
                && b.3 <= lat
                && lat <= b.4),
            "a point outside every box of its day"
        );
    }
    for day in ["2026-06-14", "2026-06-15"] {
        store::tiles::retake_bounds(conn, day).unwrap();
    }
    assert_eq!(rows(conn), migrated);
    // Migration 7 drops geometry built without line boxes; the warmer builds it again.
    assert_eq!(
        geometry::get(conn, &day_key(points[0].0, 60), 0).unwrap(),
        None
    );
}

/// Round 2 review: migration 10 left a version-9 tile cache as it was, over its budget until the
/// next put, and those tiles were built by the old rules. The upgrade now clears them (any tile
/// builds again from the day geometry), so the cache is within its limits straight away.
#[test]
fn store_migration_10_clears_the_version_9_tile_cache() {
    let db = TempDb::new("migrate-10");
    {
        let conn = Connection::open(&db.0).unwrap();
        for (i, sql) in migrations::MIGRATIONS[..9].iter().enumerate() {
            conn.execute_batch(sql).unwrap();
            conn.pragma_update(None, "user_version", i as i64 + 1)
                .unwrap();
        }
        let tx = conn.unchecked_transaction().unwrap();
        // More rows than the row budget, and more bytes than the byte budget.
        for i in 0..store::tiles::MAX_STORED_TILES + 1 {
            tx.execute(
                "INSERT INTO tiles (z, x, y, etag, payload) VALUES (16, ?1, 0, '\"v9\"', ?2)",
                rusqlite::params![i, vec![1u8; 64]],
            )
            .unwrap();
        }
        let big = vec![2u8; 1 << 20];
        for i in 0..65 {
            tx.execute(
                "INSERT INTO tiles (z, x, y, etag, payload) VALUES (15, ?1, 0, '\"v9\"', ?2)",
                rusqlite::params![i, big],
            )
            .unwrap();
        }
        tx.commit().unwrap();
    }
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    let (rows, bytes) = store::tiles::cache_size(conn).unwrap();
    assert!(rows <= store::tiles::MAX_STORED_TILES, "{rows} rows");
    assert!(
        bytes <= store::tiles::MAX_STORED_TILE_BYTES,
        "{bytes} bytes"
    );
    let left: i64 = conn
        .query_row("SELECT count(*) FROM tiles", [], |r| r.get(0))
        .unwrap();
    assert_eq!(left, 0, "no tile built by the version 9 rules survives");
    assert_eq!((rows, bytes), (0, 0));
}

/// A latitude no other fixture uses, stored by SQLite as these eight big-endian bytes.
const CARVE_LAT: f64 = 51.123_456_789_012_3;

fn carvable(path: &std::path::Path) -> bool {
    let bytes = std::fs::read(path).unwrap();
    let needle = CARVE_LAT.to_be_bytes();
    bytes.windows(needle.len()).any(|w| w == needle)
}

fn carve_point() -> NewPoint {
    NewPoint {
        lat: CARVE_LAT,
        ..point(1_700_000_000_000)
    }
}

#[test]
fn store_deleted_points_leave_no_coordinates_in_the_file() {
    let db = TempDb::new("secure-delete");
    let store = Store::open(&db.0).unwrap();
    assert!(insert_point(store.conn(), &carve_point()).unwrap());
    store.conn().execute("DELETE FROM points", []).unwrap();
    drop(store);
    assert!(
        !carvable(&db.0),
        "a deleted point's latitude is still in the database file"
    );
}

/// The days of the box index tests, each a point of its own apart from the others.
const BOX_POINTS: [(i64, f64, f64); 3] = [
    (1_781_420_400_000, 50.0, 10.0),
    (1_781_506_800_000, 51.234_5, 11.345_6),
    (1_781_593_200_000, 52.345_6, 12.456_7),
];

/// The four edges of the boxes of `day` as the R*Tree stores them, 32-bit and big-endian.
fn box_edges(conn: &Connection, day: &str) -> Vec<[u8; 4]> {
    store::tiles::day_boxes(conn, day)
        .unwrap()
        .iter()
        .flat_map(|b| [b.min_lon, b.max_lon, b.min_lat, b.max_lat])
        .map(|edge| (edge as f32).to_be_bytes())
        .collect()
}

fn holds_any(path: &std::path::Path, needles: &[[u8; 4]]) -> bool {
    let bytes = std::fs::read(path).unwrap();
    bytes.windows(4).any(|w| needles.iter().any(|n| w == n))
}

/// The box index keeps the outermost coordinates of each day. SQLite leaves the last box of a node
/// readable behind the ones it still counts, so deleting the newest day left its box in the file.
#[test]
fn store_a_deleted_days_box_leaves_no_coordinates_in_the_file() {
    let db = TempDb::new("box-delete");
    let store = Store::open(&db.0).unwrap();
    for (t, lat, lon) in BOX_POINTS {
        let p = NewPoint {
            lat,
            lon,
            ..point(t)
        };
        assert!(insert_point(store.conn(), &p).unwrap());
    }
    let day = day_key(BOX_POINTS[2].0, 60);
    let edges = box_edges(store.conn(), &day);
    assert_eq!(edges.len(), 4);
    store::truncate_wal(store.conn());
    assert!(holds_any(&db.0, &edges), "fixture must hold the box");
    store
        .conn()
        .execute("DELETE FROM points WHERE day = ?1", [&day])
        .unwrap();
    store::tiles::retake_bounds(store.conn(), &day).unwrap();
    drop(store);
    assert!(
        !holds_any(&db.0, &edges),
        "a deleted day's box is still in the database file"
    );
    let store = Store::open(&db.0).unwrap();
    let kept = day_key(BOX_POINTS[0].0, 60);
    assert_eq!(box_edges(store.conn(), &kept).len(), 4);
    let sound: String = store
        .conn()
        .query_row("SELECT rtreecheck('day_bounds')", [], |r| r.get(0))
        .unwrap();
    assert_eq!(sound, "ok");
}

/// A database whose days were deleted by an older hub is cleared when this one opens it.
#[test]
fn store_opening_clears_boxes_an_older_hub_left() {
    let db = TempDb::new("box-older");
    let day = day_key(BOX_POINTS[2].0, 60);
    let edges = {
        let store = Store::open(&db.0).unwrap();
        for (t, lat, lon) in BOX_POINTS {
            let p = NewPoint {
                lat,
                lon,
                ..point(t)
            };
            assert!(insert_point(store.conn(), &p).unwrap());
        }
        let edges = box_edges(store.conn(), &day);
        store
            .conn()
            .execute("DELETE FROM points WHERE day = ?1", [&day])
            .unwrap();
        // What an older hub did, and no more.
        store
            .conn()
            .execute("DELETE FROM day_bounds WHERE day = ?1", [&day])
            .unwrap();
        edges
    };
    assert!(holds_any(&db.0, &edges), "fixture must start with residue");
    drop(Store::open(&db.0).unwrap());
    assert!(!holds_any(&db.0, &edges), "the box is still in the file");
}

#[test]
fn store_scrub_clears_residue_left_by_an_older_hub_once() {
    let db = TempDb::new("scrub");
    {
        // An older hub: migrated, then a point deleted without secure delete.
        let mut conn = Connection::open(&db.0).unwrap();
        conn.pragma_update(None, "journal_mode", "WAL").unwrap();
        conn.pragma_update(None, "secure_delete", false).unwrap();
        migrations::migrate(&mut conn).unwrap();
        assert!(insert_point(&conn, &carve_point()).unwrap());
        conn.execute("DELETE FROM points", []).unwrap();
    }
    assert!(carvable(&db.0), "fixture must start with residue");
    let store = Store::open(&db.0).unwrap();
    // Opening never runs the rewrite, so readiness does not wait for it on a large database.
    assert!(store::scrub_pending(store.conn()).unwrap());
    assert!(store::scrub_once(store.conn()).unwrap());
    let auto_vacuum: i64 = store
        .conn()
        .pragma_query_value(None, "auto_vacuum", |row| row.get(0))
        .unwrap();
    // 2 is INCREMENTAL: the persisted mark that the one-off scrub has run.
    assert_eq!(auto_vacuum, 2);
    assert!(!store::scrub_once(store.conn()).unwrap());
    drop(store);
    assert!(
        !carvable(&db.0),
        "upgrade left a deleted point's latitude in the database file"
    );
}

fn watch_point(ts_ms: i64, utc_offset_min: i32) -> NewPoint {
    NewPoint {
        device_id: "watch-a".to_owned(),
        utc_offset_min,
        source: Source::Watch,
        ..point(ts_ms)
    }
}

/// HUB-08: a Watch privacy gap whose first successor lies in another local day still breaks the
/// edge between the two points of a day that straddle it.
#[test]
fn store_watch_gap_breaks_a_day_whose_successor_is_in_another_day() {
    let db = TempDb::new("watch-gap-day");
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    // 2026-06-14T22:30:00Z, half an hour before local midnight at +01:00.
    let gap = 1_781_476_200_000;
    let before = watch_point(gap - 60_000, 60);
    let successor = watch_point(gap + 30_000, 120);
    let after = watch_point(gap + 90_000, 60);
    let later = watch_point(gap + 150_000, 60);
    for p in [&before, &successor, &after, &later] {
        assert!(insert_point(conn, p).unwrap());
    }
    assert_eq!(day_key(before.ts_ms, 60), "2026-06-14");
    assert_eq!(day_key(successor.ts_ms, 120), "2026-06-15");
    conn.execute(
        "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('watch-a', ?1)",
        [gap],
    )
    .unwrap();

    let breaks = |day: &str| -> Vec<(i64, bool)> {
        geometry::day_points(conn, day)
            .unwrap()
            .into_iter()
            .map(|p| (p.ts_ms, p.break_before))
            .collect()
    };
    assert_eq!(
        breaks("2026-06-14"),
        vec![
            (before.ts_ms, false),
            (after.ts_ms, true),
            (later.ts_ms, false)
        ]
    );
    assert_eq!(breaks("2026-06-15"), vec![(successor.ts_ms, true)]);
    // Both days' cached geometry goes when the gap arrives after their points.
    assert_eq!(
        geometry::watch_gap_days(conn, "watch-a", gap)
            .unwrap()
            .into_iter()
            .collect::<Vec<_>>(),
        ["2026-06-14", "2026-06-15"]
    );
    let plan = plan(conn, &geometry::day_points_sql(), ("2026-06-14", 5001, 0));
    assert!(
        !plan.contains("SCAN points") && !plan.contains("SCAN prev"),
        "{plan}"
    );

    // Another install's gap at the same instant breaks nothing of this one.
    conn.execute("DELETE FROM watch_privacy_gap", []).unwrap();
    conn.execute(
        "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('watch-b', ?1)",
        [gap],
    )
    .unwrap();
    assert!(breaks("2026-06-14").iter().all(|&(_, b)| !b));
    assert!(breaks("2026-06-15").iter().all(|&(_, b)| !b));
}

/// Every stored column of every point, typed, in row order.
fn stored_points(conn: &Connection) -> Vec<Vec<Value>> {
    let mut stmt = conn.prepare("SELECT * FROM points ORDER BY id").unwrap();
    let columns = stmt.column_count();
    stmt.query_map([], |r| (0..columns).map(|i| r.get::<_, Value>(i)).collect())
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

/// What migration 14 may touch for one day: its geometry and line box rows, its generation and
/// whether its stored summary is current.
fn derived(conn: &Connection, day: &str) -> (i64, i64, i64, bool) {
    let count = |table: &str| -> i64 {
        conn.query_row(
            &format!("SELECT count(*) FROM {table} WHERE day = ?1"),
            [day],
            |r| r.get(0),
        )
        .unwrap()
    };
    let rows = geometry::day_rows(conn, day, day, None, 1).unwrap();
    (
        count("day_geometry"),
        count("day_line_boxes"),
        generation(conn, day),
        rows[0].summary.is_some(),
    )
}

fn tile_count(conn: &Connection) -> i64 {
    conn.query_row("SELECT count(*) FROM tiles", [], |r| r.get(0))
        .unwrap()
}

/// HUB-08: lines an older hub built across a Watch privacy gap are dropped once on upgrade, with
/// every stored tile, and rebuild under the current rule; a day without Watch points keeps its own.
#[test]
fn store_upgrade_drops_watch_geometry_built_before_the_gap_rule() {
    let db = TempDb::new("watch-gap-upgrade");
    let gap = 1_781_476_200_000;
    let (watch_day, other_day) = ("2026-06-14", "2026-06-11");
    let mut conn = Connection::open(&db.0).unwrap();
    migrations::migrate_to(&mut conn, 13).unwrap();
    // A short walk, one minute or two apart: only the gap can split it.
    for (i, offset) in [-60_000, -30_000, 90_000, 120_000].into_iter().enumerate() {
        let p = NewPoint {
            lon: 10.0 + i as f64 * 1e-3,
            ..watch_point(gap + offset, 60)
        };
        assert!(insert_point(&conn, &p).unwrap());
    }
    assert!(insert_point(&conn, &point(gap - 3 * 86_400_000)).unwrap());
    conn.execute(
        "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('watch-a', ?1)",
        [gap],
    )
    .unwrap();
    for day in [watch_day, other_day] {
        geometry::put(&conn, day, 0, "{}", 0).unwrap();
        geometry::put_boxes(&conn, day, 0, &[0]).unwrap();
        conn.execute(
            "INSERT INTO day_summary (day, generation, distance_m, duration_s, max_speed_mps,
                 point_count)
             SELECT day, generation, 1.0, 1, NULL, point_count FROM day_index WHERE day = ?1",
            [day],
        )
        .unwrap();
    }
    conn.execute(
        "INSERT INTO tiles (z, x, y, etag, payload) VALUES (3, 4, 2, 'e', x'00')",
        [],
    )
    .unwrap();
    let points = stored_points(&conn);
    assert_eq!(points.len(), 5);
    let watch_before = derived(&conn, watch_day);
    let other_before = derived(&conn, other_day);
    assert_eq!(
        (watch_before.0, watch_before.1, watch_before.3),
        (1, 1, true)
    );
    assert_eq!(
        (other_before.0, other_before.1, other_before.3),
        (1, 1, true)
    );

    // Interrupt migration 14 at its last statement: nothing of it may remain.
    conn.execute_batch(
        "CREATE TEMP TRIGGER interrupt BEFORE DELETE ON main.tiles
         BEGIN SELECT RAISE(ABORT, 'interrupted'); END;",
    )
    .unwrap();
    let error = migrations::migrate_to(&mut conn, 14).unwrap_err();
    assert!(error.to_string().contains("interrupted"), "{error}");
    assert_eq!(migrations::version(&conn).unwrap(), 13);
    assert_eq!(derived(&conn, watch_day), watch_before);
    assert_eq!(derived(&conn, other_day), other_before);
    assert_eq!(tile_count(&conn), 1);
    assert_eq!(stored_points(&conn), points);
    drop(conn);

    // The retry, on a new connection as after a restart, checked before any later purge.
    let mut conn = Connection::open(&db.0).unwrap();
    assert_eq!(migrations::migrate_to(&mut conn, 14).unwrap(), 1);
    assert_eq!(derived(&conn, watch_day), (0, 0, watch_before.2 + 1, false));
    assert_eq!(derived(&conn, other_day), other_before);
    assert_eq!(tile_count(&conn), 0);
    assert_eq!(stored_points(&conn), points);
    drop(conn);

    // The rest of the upgrade keeps every point, and the rebuilt day breaks at the gap.
    let store = Store::open(&db.0).unwrap();
    let conn = store.conn();
    assert_eq!(migrations::version(conn).unwrap(), migrations::LATEST);
    assert_eq!(stored_points(conn), points);
    hub::geo::day::rebuild_day(conn, watch_day).unwrap();
    let (lines, _) = hub::geo::day::cached_lines(conn, watch_day, 0).unwrap();
    let ends: Vec<_> = lines
        .iter()
        .map(|line| {
            (
                line.coordinates.first().unwrap()[0],
                line.coordinates.last().unwrap()[0],
            )
        })
        .collect();
    assert_eq!(ends.len(), 2, "{ends:?}");
    assert!(ends[0].1 < 10.0015 && ends[1].0 > 10.0015, "{ends:?}");
}

/// S1: a database this hub creates needs no one-off rewrite at a later start.
#[test]
fn store_new_database_needs_no_scrub() {
    let db = TempDb::new("scrub-new");
    let store = Store::open(&db.0).unwrap();
    assert!(!store::scrub_pending(store.conn()).unwrap());
}
