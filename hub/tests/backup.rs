//! `backup::snapshot`: a `VACUUM INTO` copy holding exactly the points written before it.

use std::collections::BTreeSet;
use std::path::PathBuf;

use hub::backup;
use hub::store::Store;
use hub::store::points::{NewPoint, Source, insert_point};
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

fn timestamps(conn: &Connection) -> BTreeSet<i64> {
    let mut stmt = conn.prepare("SELECT ts_ms FROM points").unwrap();
    stmt.query_map([], |row| row.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

const NOW: i64 = 1_781_420_570_000; // 2026-06-14T07:02:50Z

#[test]
fn backup_snapshot_holds_exactly_the_points_written_before_it() {
    let dir = TempDir::new("points");
    let database = dir.0.join("hub.sqlite");
    let mut store = Store::open(&database).unwrap();
    let before: BTreeSet<i64> = (0..50).map(|i| NOW + i * 1000).collect();
    for ts in &before {
        assert!(insert_point(store.conn(), &point(*ts)).unwrap());
    }

    let pending = store.conn_mut().transaction().unwrap();
    for i in 50..80 {
        assert!(insert_point(&pending, &point(NOW + i * 1000)).unwrap());
    }
    let out = dir.0.join("out");
    let snap = backup::snapshot_file(&database, &out, NOW).unwrap();
    assert_eq!(snap, out.join("trackex-20260614T070250Z.sqlite"));

    pending.commit().unwrap();
    assert_eq!(timestamps(store.conn()).len(), 80);

    let copy = Connection::open_with_flags(&snap, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let integrity: String = copy
        .query_row("PRAGMA integrity_check", [], |row| row.get(0))
        .unwrap();
    assert_eq!(integrity, "ok");
    assert_eq!(timestamps(&copy), before);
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
