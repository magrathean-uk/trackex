//! Store schema and migration tests.

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use hub::store;
use rusqlite::Connection;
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
    for table in [
        "points",
        "deleted_keys",
        "devices",
        "invitations",
        "day_geometry",
    ] {
        assert!(!columns(conn, table).is_empty(), "missing table {table}");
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
