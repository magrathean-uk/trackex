//! `backup::snapshot`: a `VACUUM INTO` copy holding exactly the points written before it.

use std::path::PathBuf;

use hub::backup;
use hub::store::Store;
use hub::store::points::{Event, NewPoint, Source, day_key, insert_point};
use rusqlite::{Connection, OpenFlags};

/// A scratch directory under the routed temporary directory, removed on drop.
struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-backup-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn point(ts_ms: i64) -> NewPoint {
    NewPoint {
        device_id: "fixture-phone".to_owned(),
        ts_ms,
        utc_offset_min: 0,
        lat: 50.0,
        lon: 10.0,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 1.0,
        course: 0.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

/// Every stored point with its local day, in the order of its key (device, time, source).
fn stored(conn: &Connection) -> Vec<(NewPoint, String)> {
    let mut stmt = conn
        .prepare(
            "SELECT device_id, ts_ms, utc_offset_min, lat, lon, altitude, horizontal_accuracy,
                    speed, course, source, event, synthetic, break_before, keep, import_run, day
             FROM points ORDER BY device_id, ts_ms, source",
        )
        .unwrap();
    stmt.query_map([], |row| {
        let source = match row.get::<_, String>(9)?.as_str() {
            "phone" => Source::Phone,
            "watch" => Source::Watch,
            "gpx" => Source::Gpx,
            other => panic!("unexpected source {other}"),
        };
        let event = row
            .get::<_, Option<String>>(10)?
            .map(|event| match event.as_str() {
                "arrived" => Event::Arrived,
                "left" => Event::Left,
                other => panic!("unexpected event {other}"),
            });
        let point = NewPoint {
            device_id: row.get(0)?,
            ts_ms: row.get(1)?,
            utc_offset_min: row.get(2)?,
            lat: row.get(3)?,
            lon: row.get(4)?,
            altitude: row.get(5)?,
            horizontal_accuracy: row.get(6)?,
            speed: row.get(7)?,
            course: row.get(8)?,
            source,
            event,
            synthetic: row.get(11)?,
            break_before: row.get(12)?,
            keep: row.get(13)?,
            import_run: row.get(14)?,
        };
        Ok((point, row.get(15)?))
    })
    .unwrap()
    .map(Result::unwrap)
    .collect()
}

/// What [`stored`] reads once exactly `points` are stored.
fn expected(points: &[NewPoint]) -> Vec<(NewPoint, String)> {
    let mut rows: Vec<_> = points
        .iter()
        .map(|p| (p.clone(), day_key(p.ts_ms, p.utc_offset_min)))
        .collect();
    rows.sort_by(|(a, _), (b, _)| {
        (&a.device_id, a.ts_ms, a.source.as_str()).cmp(&(&b.device_id, b.ts_ms, b.source.as_str()))
    });
    rows
}

const NOW: i64 = 1_781_420_570_000; // 2026-06-14T07:02:50Z

/// Points that share instants: a phone and a Watch fix at one time on the same local day, and at
/// another on different local days, and an imported fix at that time too.
fn overlapping_points() -> Vec<NewPoint> {
    let mut points: Vec<NewPoint> = (0..50).map(|i| point(NOW + i * 1000)).collect();
    let mut watch = point(NOW);
    watch.device_id = "fixture-watch".to_owned();
    watch.source = Source::Watch;
    watch.lat = 50.001;
    watch.altitude = Some(12.5);
    watch.event = Some(Event::Arrived);
    watch.break_before = true;
    points.push(watch);
    // Eight hours behind UTC it is still 13 June; the phone's fix at this instant is on the 14th.
    let mut west = point(NOW + 1000);
    west.device_id = "fixture-watch".to_owned();
    west.source = Source::Watch;
    west.utc_offset_min = -480;
    points.push(west);
    let mut imported = point(NOW + 1000);
    imported.device_id = "import".to_owned();
    imported.source = Source::Gpx;
    imported.keep = true;
    imported.import_run = Some("synthetic-run".to_owned());
    points.push(imported);
    points
}

#[test]
fn backup_snapshot_holds_exactly_the_points_written_before_it() {
    let dir = TempDir::new("points");
    let database = dir.0.join("hub.sqlite");
    let mut store = Store::open(&database).unwrap();
    let before = overlapping_points();
    for p in &before {
        assert!(insert_point(store.conn(), p).unwrap());
    }

    let pending = store.conn_mut().transaction().unwrap();
    for i in 50..80 {
        assert!(insert_point(&pending, &point(NOW + i * 1000)).unwrap());
    }
    let out = dir.0.join("out");
    let snap = backup::snapshot_file(&database, &out, NOW).unwrap();
    assert_eq!(snap, out.join("trackex-20260614T070250Z.sqlite"));

    pending.commit().unwrap();
    assert_eq!(stored(store.conn()).len(), before.len() + 30);

    let copy = Connection::open_with_flags(&snap, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let integrity: String = copy
        .query_row("PRAGMA integrity_check", [], |row| row.get(0))
        .unwrap();
    assert_eq!(integrity, "ok");
    assert_eq!(stored(&copy), expected(&before));
    let journal: String = copy
        .query_row("PRAGMA journal_mode", [], |row| row.get(0))
        .unwrap();
    assert_ne!(journal, "wal", "a snapshot is a single self-contained file");

    // Only the snapshot is in the directory: no partial file is left behind.
    let names: Vec<_> = std::fs::read_dir(&out)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    assert_eq!(names, ["trackex-20260614T070250Z.sqlite"]);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&snap).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        let dir_mode = std::fs::metadata(&out).unwrap().permissions().mode();
        assert_eq!(
            dir_mode & 0o777,
            0o700,
            "the output directory is created private"
        );
    }
}

/// The comparison the snapshot test relies on: a row lost, gained or exchanged is a difference,
/// also where another row keeps its instant in the set.
#[test]
fn backup_comparison_tells_apart_points_at_one_instant() {
    let dir = TempDir::new("identity");
    let store = Store::open(&dir.0.join("hub.sqlite")).unwrap();
    let points = overlapping_points();
    for p in &points {
        assert!(insert_point(store.conn(), p).unwrap());
    }
    let wanted = expected(&points);
    assert_eq!(stored(store.conn()), wanted);
    let days_at = |ts_ms| {
        wanted
            .iter()
            .filter(|(p, _)| p.ts_ms == ts_ms)
            .map(|(_, day)| day.as_str())
            .collect::<Vec<_>>()
    };
    assert_eq!(
        days_at(NOW + 1000),
        ["2026-06-14", "2026-06-13", "2026-06-14"]
    );

    let remove_phone = |conn: &Connection, ts_ms: i64| {
        let removed = conn
            .execute(
                "DELETE FROM points WHERE source = 'phone' AND ts_ms = ?1",
                [ts_ms],
            )
            .unwrap();
        assert_eq!(removed, 1);
    };
    let add_watch = |conn: &Connection| {
        let mut extra = point(NOW + 2000);
        extra.device_id = "fixture-watch".to_owned();
        extra.source = Source::Watch;
        assert!(insert_point(conn, &extra).unwrap());
    };
    type Change<'a> = (&'static str, &'a dyn Fn(&Connection));
    let changes: [Change<'_>; 4] = [
        // The Watch row at `NOW` keeps that instant in the copy.
        ("omission", &|conn| remove_phone(conn, NOW)),
        ("addition", &add_watch),
        ("substitution", &|conn| {
            remove_phone(conn, NOW + 2000);
            add_watch(conn);
        }),
        ("changed field", &|conn| {
            conn.execute(
                "UPDATE points SET lat = 50.5 WHERE source = 'watch' AND ts_ms = ?1",
                [NOW],
            )
            .unwrap();
        }),
    ];
    for (name, change) in changes {
        let tx = store.conn().unchecked_transaction().unwrap();
        change(&tx);
        assert_ne!(stored(&tx), wanted, "{name}");
        tx.rollback().unwrap();
    }
}

#[test]
fn backup_never_overwrites_an_existing_snapshot() {
    let dir = TempDir::new("exists");
    let store = Store::open(&dir.0.join("hub.sqlite")).unwrap();
    insert_point(store.conn(), &point(NOW)).unwrap();
    let out = dir.0.join("out");
    let first = backup::snapshot(store.conn(), &out, NOW).unwrap();
    let bytes = std::fs::read(&first).unwrap();
    insert_point(store.conn(), &point(NOW + 1)).unwrap();
    let err = backup::snapshot(store.conn(), &out, NOW).unwrap_err();
    assert!(
        matches!(err, backup::BackupError::Exists(ref p) if *p == first),
        "{err:?}"
    );
    assert_eq!(std::fs::read(&first).unwrap(), bytes);
    assert_eq!(std::fs::read_dir(&out).unwrap().count(), 1);
}

#[test]
fn backup_of_a_missing_database_fails_and_creates_nothing() {
    let dir = TempDir::new("missing");
    let missing = dir.0.join("absent.sqlite");
    let out = dir.0.join("out");
    assert!(backup::snapshot_file(&missing, &out, NOW).is_err());
    assert!(!missing.exists());
    let left = std::fs::read_dir(&out).map(|d| d.count()).unwrap_or(0);
    assert_eq!(left, 0);
}

#[test]
fn backup_stamp_is_utc() {
    assert_eq!(backup::utc_stamp(0), "19700101T000000Z");
    assert_eq!(backup::utc_stamp(1_709_251_199_999), "20240229T235959Z");
    assert_eq!(
        backup::snapshot_name(NOW),
        "trackex-20260614T070250Z.sqlite"
    );
}

/// Review medium: a snapshot stages in a file of its own, so another writer's staging file at
/// the old shared name (`.trackex-<stamp>.sqlite.partial`) is never removed or reused.
#[test]
fn snapshot_leaves_another_writers_staging_file_alone() {
    let dir = TempDir::new("staging");
    let store = Store::open(&dir.0.join("hub.sqlite")).unwrap();
    let out = dir.0.join("out");
    std::fs::create_dir_all(&out).unwrap();
    let now = 1_781_420_570_000;
    let other = out.join(format!(".{}.partial", backup::snapshot_name(now)));
    std::fs::write(&other, b"another writer").unwrap();
    let snap = backup::snapshot(store.conn(), &out, now).unwrap();
    assert!(snap.exists());
    assert_eq!(std::fs::read(&other).unwrap(), b"another writer");
}

#[test]
fn prune_keeps_the_newest_snapshots_only() {
    let dir = TempDir::new("prune");
    for stamp in ["20260101T000000Z", "20260103T000000Z", "20260102T000000Z"] {
        std::fs::write(dir.0.join(format!("trackex-{stamp}.sqlite")), b"x").unwrap();
    }
    std::fs::write(dir.0.join("notes.txt"), b"x").unwrap();
    let newest = dir.0.join("trackex-20260103T000000Z.sqlite");
    let removed = backup::prune(&dir.0, 2, &newest, true).unwrap();
    assert_eq!(removed, [dir.0.join("trackex-20260101T000000Z.sqlite")]);
    assert!(dir.0.join("notes.txt").exists());
    assert!(backup::prune(&dir.0, 2, &newest, true).unwrap().is_empty());
}

/// F-244: under a wrong clock the snapshot just taken can sort before the others; it still stays.
#[test]
fn prune_never_removes_the_snapshot_just_published() {
    let dir = TempDir::new("prune-future");
    for stamp in ["29990101T000000Z", "29990102T000000Z", "29990103T000000Z"] {
        std::fs::write(dir.0.join(format!("trackex-{stamp}.sqlite")), b"x").unwrap();
    }
    let published = dir.0.join(backup::snapshot_name(NOW));
    std::fs::write(&published, b"new").unwrap();
    let removed = backup::prune(&dir.0, 3, &published, true).unwrap();
    assert_eq!(removed, [dir.0.join("trackex-29990101T000000Z.sqlite")]);
    assert!(published.exists());
}

/// An upgrade that keeps failing takes a snapshot at every start: the only one at the schema it
/// started from stays until the upgrade succeeds, and only then does the limit apply to it.
#[test]
fn prune_keeps_the_only_snapshot_of_a_schema_until_the_upgrade_finishes() {
    let dir = TempDir::new("prune-schema");
    let snapshot = |stamp: &str, version: u32| {
        let path = dir.0.join(format!("trackex-{stamp}.sqlite"));
        let conn = Connection::open(&path).unwrap();
        conn.pragma_update(None, "user_version", version).unwrap();
        path
    };
    let original = snapshot("20260101T000000Z", 1);
    let first_retry = snapshot("20260102T000000Z", 2);
    let second_retry = snapshot("20260103T000000Z", 2);
    let newest = snapshot("20260104T000000Z", 2);

    let removed = backup::prune(&dir.0, 3, &newest, false).unwrap();
    assert_eq!(removed, [first_retry]);
    // Even over the limit, only a repeated schema version goes while the upgrade is unfinished.
    let removed = backup::prune(&dir.0, 1, &newest, false).unwrap();
    assert_eq!(removed, [second_retry]);
    assert!(original.exists() && newest.exists());

    let removed = backup::prune(&dir.0, 1, &newest, true).unwrap();
    assert_eq!(removed, [original]);
    assert!(newest.exists());
}

/// F-022: the staging file and journal a killed snapshot leaves are removed by the next one, but
/// never while another snapshot writes into the directory.
#[cfg(unix)]
#[test]
fn snapshot_removes_what_an_interrupted_one_left() {
    let dir = TempDir::new("stale");
    let database = dir.0.join("hub.sqlite");
    drop(Store::open(&database).unwrap());
    let out = dir.0.join("out");
    std::fs::create_dir_all(&out).unwrap();
    let stale = out.join(".trackex-20260101T000000Z.sqlite.123-0.partial");
    let journal = out.join(".trackex-20260101T000000Z.sqlite.123-0.partial-journal");
    let other = out.join(".notes.partial");
    for file in [&stale, &journal, &other] {
        std::fs::write(file, b"half").unwrap();
    }

    // A live snapshot holds the directory's lock: its file is left alone until it is done.
    let writer = std::fs::File::open(&out).unwrap();
    writer.lock().unwrap();
    let next = std::thread::spawn({
        let out = out.clone();
        move || backup::snapshot_file(&database, &out, NOW).unwrap()
    });
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert!(stale.exists() && !next.is_finished());
    drop(writer);

    let snapshot = next.join().unwrap();
    assert!(snapshot.exists() && other.exists());
    assert!(!stale.exists() && !journal.exists());
}
