//! Overlapping backups, the live database beside them and the note `status` reads, on synthetic
//! data only.
#![cfg(unix)]

use std::fs::{self, File};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::Duration;

use hub::backup;
use hub::cli::PRE_UPGRADE_KEPT;
use hub::store::{Store, migrations};
use rusqlite::{Connection, OpenFlags};

/// 2026-06-14T07:02:50Z.
const NOW: i64 = 1_781_420_570_000;
/// Long enough for a thread that is not made to wait to have finished its work.
const SETTLE: Duration = Duration::from_millis(300);

/// A private scratch directory, removed on drop.
struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
            "trackex-backup-safety-{}",
            hub::auth::token::new_uuid()
        ));
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        Self(dir)
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    /// Writes `hub.toml` naming `database`.
    fn configure(&self, database: &Path, extra: &str) {
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        fs::write(
            self.path("hub.toml"),
            format!("bind = \"127.0.0.1:{port}\"\ndatabase = {database:?}\n{extra}"),
        )
        .unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(self.path("hub.toml"))
            .args(args)
            .output()
            .unwrap()
    }

    fn last_backup(&self) -> serde_json::Value {
        let out = self.run(&["status"]);
        assert!(out.status.success(), "{}", text(&out.stderr));
        let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
        value["last_backup"].clone()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn snapshots(dir: &Path) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            let name = path.file_name().unwrap().to_string_lossy();
            name.starts_with("trackex-") && name.ends_with(".sqlite")
        })
        .collect();
    found.sort();
    found
}

#[track_caller]
fn assert_complete(database: &Path) {
    let conn = Connection::open_with_flags(database, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let integrity: String = conn
        .pragma_query_value(None, "integrity_check", |r| r.get(0))
        .unwrap();
    assert!(integrity == "ok", "a database failed its integrity check");
}

/// A database one schema version behind this build.
fn older_database(path: &Path) {
    let mut conn = Connection::open(path).unwrap();
    migrations::migrate_to(&mut conn, migrations::LATEST - 1).unwrap();
    drop(conn);
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

/// Retention waits for whoever holds the directory: without the lock two of them list the same
/// files and each removes the other's.
#[test]
fn retention_waits_for_the_directory_lock() {
    let scratch = Scratch::new();
    let older = scratch.path("trackex-20260101T000000Z.sqlite");
    let newer = scratch.path("trackex-20260102T000000Z.sqlite");
    for file in [&older, &newer] {
        fs::write(file, b"synthetic").unwrap();
    }
    let holder = File::open(&scratch.0).unwrap();
    holder.lock().unwrap();
    let pruning = std::thread::spawn({
        let (dir, newer) = (scratch.0.clone(), newer.clone());
        move || backup::prune(&dir, 1, &newer, true).unwrap()
    });
    std::thread::sleep(SETTLE);
    assert!(
        !pruning.is_finished() && older.exists(),
        "retention ran beside the lock's holder"
    );
    drop(holder);
    assert_eq!(pruning.join().unwrap(), [older]);
}

/// A second backup that arrives between the first one's publication and its retention waits, so
/// one complete copy is left: with the second clock right, wrong, and in an unfinished upgrade.
#[test]
fn overlapping_backups_keeping_one_copy_always_leave_one() {
    for (offset_ms, finished) in [(1_000, true), (-3_600_000, true), (1_000, false)] {
        let scratch = Scratch::new();
        let database = scratch.path("hub.sqlite");
        drop(Store::open(&database).unwrap());
        let out = scratch.path("copies");

        let first = backup::publish_file(&database, &out, NOW).unwrap();
        let second = std::thread::spawn({
            let (database, out) = (database.clone(), out.clone());
            move || {
                let second = backup::publish_file(&database, &out, NOW + offset_ms).unwrap();
                second.prune(1, finished, &database).unwrap();
                second.path().to_path_buf()
            }
        });
        std::thread::sleep(SETTLE);
        assert!(!second.is_finished(), "published beside the lock's holder");
        assert_eq!(snapshots(&out), [first.path()]);
        first.prune(1, finished, &database).unwrap();
        drop(first);

        let second = second.join().unwrap();
        assert_eq!(snapshots(&out), std::slice::from_ref(&second));
        assert_complete(&second);
    }
}

/// The configured database is a link to an older-schema file under a snapshot's name in
/// `pre-upgrade/`: the upgrade prunes before and after migrating, and neither takes it.
#[test]
fn an_upgrade_never_prunes_a_database_linked_into_its_snapshot_directory() {
    let scratch = Scratch::new();
    let dir = scratch.path("pre-upgrade");
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    // The oldest name, so the first to go if it were counted.
    let live = dir.join("trackex-20200101T000000Z.sqlite");
    older_database(&live);
    for day in 1..=4 {
        fs::write(
            dir.join(format!("trackex-2026010{day}T000000Z.sqlite")),
            b"x",
        )
        .unwrap();
    }
    let configured = scratch.path("hub.sqlite");
    symlink(&live, &configured).unwrap();
    scratch.configure(&configured, "backup_before_upgrade = true\n");

    let out = scratch.run(&["migrate"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert!(live.exists(), "{}", text(&out.stderr));
    assert_complete(&live);
    let version = migrations::version(&Connection::open(&configured).unwrap()).unwrap();
    assert_eq!(version, migrations::LATEST);
    // The usual number of copies, and the database besides.
    assert_eq!(snapshots(&dir).len(), PRE_UPGRADE_KEPT + 1);
}

/// Both pruning passes leave the linked database byte for byte as it was.
#[test]
fn both_pruning_passes_leave_a_linked_database_unchanged() {
    let scratch = Scratch::new();
    let dir = scratch.path("pre-upgrade");
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let live = dir.join("trackex-20200101T000000Z.sqlite");
    older_database(&live);
    let configured = scratch.path("hub.sqlite");
    symlink(&live, &configured).unwrap();
    let before = fs::read(&live).unwrap();
    for day in 1..=4 {
        fs::write(
            dir.join(format!("trackex-2026010{day}T000000Z.sqlite")),
            b"x",
        )
        .unwrap();
    }

    let published = backup::publish_file(&configured, &dir, NOW).unwrap();
    let path = published.path().to_path_buf();
    published.prune(1, false, &configured).unwrap();
    drop(published);
    assert_eq!(fs::read(&live).unwrap(), before);
    backup::prune_sparing(&dir, 1, &path, true, &configured).unwrap();

    assert_eq!(fs::read(&live).unwrap(), before);
    assert_eq!(snapshots(&dir), [live, path]);
}

/// A custom database under the note's name, or its staging file's, survives a backup, which
/// warns that `status` will not show it.
#[test]
fn the_backup_note_never_replaces_the_database() {
    for (name, linked) in [
        ("last-backup", false),
        ("last-backup.new", false),
        ("last-backup", true),
        ("last-backup.new", true),
    ] {
        let scratch = Scratch::new();
        let configured = scratch.path(name);
        if linked {
            let real = scratch.path("hub.sqlite");
            drop(Store::open(&real).unwrap());
            symlink(&real, &configured).unwrap();
        } else {
            drop(Store::open(&configured).unwrap());
        }
        scratch.configure(&configured, "");
        let out_dir = scratch.path("copies");

        let out = scratch.run(&["backup", "--out", out_dir.to_str().unwrap()]);
        assert!(out.status.success(), "{name}: {}", text(&out.stderr));
        assert!(
            text(&out.stderr).contains("status will not show this backup"),
            "{name}: {}",
            text(&out.stderr)
        );
        let kind = fs::symlink_metadata(&configured).unwrap().file_type();
        assert_eq!(kind.is_symlink(), linked, "{name}");
        assert_complete(&configured);
        assert_eq!(snapshots(&out_dir).len(), 1);
    }
}

/// A note from before a hub was enrolled says nothing: managed status reports null without
/// opening the database, and an ordinary hub still shows it.
#[test]
fn a_managed_hub_shows_no_ordinary_backup_time() {
    let scratch = Scratch::new();
    let database = scratch.path("journal").join("hub.sqlite");
    for name in ["authority", "journal", "deltas"] {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(scratch.path(name))
            .unwrap();
    }
    let note = scratch.path("journal").join("last-backup");
    fs::write(&note, "2026-01-01T00:00:00Z").unwrap();

    scratch.configure(&database, "");
    assert_eq!(scratch.last_backup(), "2026-01-01T00:00:00Z");

    let recovery = format!(
        "[recovery]\nauthority = {:?}\njournal = {:?}\ndeltas = {:?}\n",
        scratch.path("authority"),
        scratch.path("journal"),
        scratch.path("deltas")
    );
    scratch.configure(&database, &recovery);
    assert_eq!(scratch.last_backup(), serde_json::Value::Null);
    assert!(!database.exists(), "status opened the database");
}
