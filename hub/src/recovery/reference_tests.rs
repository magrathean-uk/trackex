//! Recovery compared with a known committed state (issue 206). A reference hub takes a fixed
//! history without interruption and its rows are read after every revision. A second hub takes the
//! same history, is cut off at one step of one revision and recovers; its rows must then be exactly
//! the reference's at the last committed revision. The rows are read with plain SQL, not through
//! `logical_digest`, so a fault in the digest cannot hide itself here. Everything is offline, in a
//! temporary folder, on synthetic history. A failure names tables and never prints a row.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use rusqlite::Connection;
use rusqlite::types::Value;

use super::crash_tests::{Fixture, STEPS, cli, commits, fixture, gate, point_times, private_dir};
use super::witness::fault::{self, Mode, Step};
use super::witness::{Error, Settlement, Witness};
use crate::api::delete::Circle;
use crate::api::delete_keys::KeySet;
use crate::api::ingest::WatchPrivacyGap;
use crate::store::points::{NewPoint, Source};

const MINUTE: i64 = 60_000;
const DAY: i64 = 86_400_000;
const WATCH: &str = "00000000-0000-4000-8000-00000000000b";
/// The history after each revision: the times of its points and how many deleted keys it holds.
/// Written by hand, so that the reference hub itself is held to a known answer.
const KNOWN: [(&[i64], usize); 7] = [
    (&[], 0),
    (
        &[
            DAY,
            DAY + MINUTE,
            DAY + 2 * MINUTE,
            DAY + 3 * MINUTE,
            2 * DAY,
            3 * DAY,
            3 * DAY + MINUTE,
        ],
        0,
    ),
    // One known point again, one that arrives late and one new.
    (
        &[
            DAY,
            DAY + MINUTE,
            DAY + 90_000,
            DAY + 2 * MINUTE,
            DAY + 3 * MINUTE,
            2 * DAY,
            2 * DAY + MINUTE,
            3 * DAY,
            3 * DAY + MINUTE,
        ],
        0,
    ),
    // The second day is deleted.
    (
        &[
            DAY,
            DAY + MINUTE,
            DAY + 90_000,
            DAY + 2 * MINUTE,
            DAY + 3 * MINUTE,
            3 * DAY,
            3 * DAY + MINUTE,
        ],
        2,
    ),
    // The import is undone.
    (
        &[
            DAY,
            DAY + MINUTE,
            DAY + 90_000,
            DAY + 2 * MINUTE,
            DAY + 3 * MINUTE,
        ],
        4,
    ),
    // The area around the phone's second point is deleted.
    (&[DAY, DAY + 90_000, DAY + 2 * MINUTE, DAY + 3 * MINUTE], 5),
    // A deleted point sent again stays out; the new one is stored.
    (
        &[
            DAY,
            DAY + 90_000,
            DAY + 2 * MINUTE,
            DAY + 3 * MINUTE,
            4 * DAY,
        ],
        5,
    ),
];
const LAST: usize = KNOWN.len() - 1;

fn point(source: Source, ts_ms: i64, lat: f64) -> NewPoint {
    let (device_id, import_run) = match source {
        Source::Watch => (WATCH, None),
        Source::Gpx => ("import", Some("run-synthetic".to_owned())),
        _ => ("phone-synthetic", None),
    };
    NewPoint {
        device_id: device_id.into(),
        ts_ms,
        utc_offset_min: 0,
        lat,
        lon: 0.25,
        altitude: (source == Source::Phone).then_some(12.5),
        horizontal_accuracy: 5.0,
        speed: 1.5,
        course: 90.0,
        source,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run,
    }
}

fn open(f: &Fixture) -> (Connection, Witness) {
    let conn = Connection::open(&f.database).unwrap();
    let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    (conn, witness)
}

/// Make the change that leads to `revision`, or send it again: the operation ID is fixed.
fn apply(f: &Fixture, revision: usize) -> Result<u64, Error> {
    let (mut conn, mut witness) = open(f);
    let deltas = &f.recovery.deltas;
    let phone = |ts_ms, lat| point(Source::Phone, ts_ms, lat);
    match revision {
        1 => {
            let batch = [
                phone(DAY, 0.10),
                phone(DAY + MINUTE, 0.20),
                point(Source::Watch, DAY + 2 * MINUTE, 0.30),
                point(Source::Watch, DAY + 3 * MINUTE, 0.31),
                phone(2 * DAY, 0.40),
                point(Source::Gpx, 3 * DAY, 0.50),
                point(Source::Gpx, 3 * DAY + MINUTE, 0.51),
            ];
            let gaps = [WatchPrivacyGap {
                device_id: WATCH.into(),
                after_ms: DAY + 2 * MINUTE,
            }];
            witness
                .accept_input_with_gaps(&mut conn, deltas, "upload-first", &batch, &gaps, None)
                .map(|receipt| receipt.revision)
        }
        2 => {
            let batch = [
                phone(DAY, 0.10),
                phone(DAY + 90_000, 0.11),
                phone(2 * DAY + MINUTE, 0.41),
            ];
            witness
                .accept_input(&mut conn, deltas, "upload-second", &batch)
                .map(|receipt| receipt.revision)
        }
        3 => witness
            .delete_day(&mut conn, "delete-day", "1970-01-03")
            .map(|receipt| receipt.revision),
        4 => {
            let set = KeySet {
                source: Source::Gpx,
                run: "run-synthetic".into(),
                ts_ms: vec![3 * DAY, 3 * DAY + MINUTE],
            };
            witness
                .import_undo(&mut conn, "undo-import", &set)
                .map(|receipt| receipt.revision)
        }
        5 => {
            let circle = Circle {
                lat: 0.20,
                lon: 0.25,
                radius_m: 500.0,
            };
            witness
                .delete_area(&mut conn, "delete-area", &circle)
                .map(|receipt| receipt.revision)
        }
        6 => {
            let batch = [phone(2 * DAY, 0.40), phone(4 * DAY, 0.60)];
            witness
                .accept_input(&mut conn, deltas, "upload-late", &batch)
                .map(|receipt| receipt.revision)
        }
        other => panic!("no revision {other}"),
    }
}

/// Every table with its rows, sorted, without the columns named in `skip`.
type Rows = BTreeMap<String, Vec<String>>;

fn rows(f: &Fixture, tables: &[&str], skip: &[&str]) -> Rows {
    let conn = Connection::open(&f.database).unwrap();
    let mut all = Rows::new();
    for table in tables {
        let mut statement = conn.prepare(&format!("SELECT * FROM {table}")).unwrap();
        let kept: Vec<usize> = statement
            .column_names()
            .enumerate()
            .filter(|(_, name)| !skip.contains(name))
            .map(|(index, _)| index)
            .collect();
        let mut lines: Vec<String> = statement
            .query_map([], |row| {
                let values: rusqlite::Result<Vec<Value>> =
                    kept.iter().map(|index| row.get(*index)).collect();
                Ok(format!("{:?}", values?))
            })
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        lines.sort_unstable();
        all.insert((*table).to_owned(), lines);
    }
    all
}

/// The whole database: every table, whether the digest covers it or not. Only the random identity
/// of the history and of the file, and the fixture's random invitation, differ between two hubs.
fn whole(f: &Fixture) -> Rows {
    let conn = Connection::open(&f.database).unwrap();
    let tables: Vec<String> = conn
        .prepare(
            "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
             AND name <> 'invitations'",
        )
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    let tables: Vec<&str> = tables.iter().map(String::as_str).collect();
    rows(f, &tables, &["identity", "instance"])
}

/// The history a restore must bring back. It rebuilds the rest and numbers the points anew.
fn history(f: &Fixture) -> Rows {
    let tables = ["points", "deleted_keys", "watch_privacy_gap", "purged_run"];
    rows(f, &tables, &["id"])
}

fn differing(left: &Rows, right: &Rows) -> Vec<String> {
    let mut tables: Vec<&String> = left.keys().chain(right.keys()).collect();
    tables.sort_unstable();
    tables.dedup();
    tables
        .into_iter()
        .filter(|table| left.get(*table) != right.get(*table))
        .cloned()
        .collect()
}

fn assert_same(found: &Rows, reference: &Rows, context: &str) {
    let tables = differing(found, reference);
    assert!(tables.is_empty(), "{context}: different rows in {tables:?}");
}

struct Reference {
    whole: Vec<Rows>,
    history: Vec<Rows>,
}

/// The uninterrupted hub, read after every revision and held to the hand-written answer.
fn reference() -> Reference {
    let f = fixture();
    let mut states = Reference {
        whole: Vec::new(),
        history: Vec::new(),
    };
    for (revision, (times, deleted)) in KNOWN.iter().enumerate() {
        if revision > 0 {
            assert_eq!(apply(&f, revision).unwrap(), revision as u64);
        }
        let history = history(&f);
        assert_eq!(point_times(&f), *times, "revision {revision}");
        assert_eq!(
            history["deleted_keys"].len(),
            *deleted,
            "revision {revision}"
        );
        states.whole.push(whole(&f));
        states.history.push(history);
    }
    assert_eq!(states.history[LAST]["watch_privacy_gap"].len(), 1);
    states
}

/// The files of the three recovery roots, database and write-ahead log included.
type Files = Vec<(PathBuf, Vec<u8>)>;

fn roots(f: &Fixture) -> [&Path; 3] {
    [
        &f.recovery.authority,
        &f.recovery.journal,
        &f.recovery.deltas,
    ]
}

fn files(root: &Path, found: &mut Files) {
    for entry in std::fs::read_dir(root).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            files(&path, found);
        } else {
            let bytes = std::fs::read(&path).unwrap();
            found.push((path, bytes));
        }
    }
}

/// Replace everything in `roots` with the files `saved` from them earlier.
fn put_back(roots: &[&Path], saved: &Files) {
    let mut now = Files::new();
    for root in roots {
        files(root, &mut now);
    }
    for (path, _) in now {
        std::fs::remove_file(path).unwrap();
    }
    for (path, bytes) in saved {
        std::fs::write(path, bytes).unwrap();
        let private = std::os::unix::fs::PermissionsExt::from_mode(0o600);
        std::fs::set_permissions(path, private).unwrap();
    }
}

/// Make the change that leads to `revision` and leave the disk as it was when the writer reached
/// `step`, as if the process had been killed there: its connection never closed, so what SQLite
/// had committed is still only in the write-ahead log.
fn killed_at(f: &Fixture, revision: usize, step: Step) {
    let reached = fault::pause(&f.database, step);
    let mut left = Files::new();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            reached.wait();
            for root in roots(f) {
                files(root, &mut left);
            }
            reached.wait();
        });
        apply(f, revision).unwrap();
    });
    let log = PathBuf::from(format!("{}-wal", f.database.display()));
    let logged = left
        .iter()
        .any(|(path, bytes)| *path == log && !bytes.is_empty());
    assert!(
        logged || !commits(step),
        "{step:?}: nothing left in the log"
    );

    put_back(&roots(f), &left);
}

#[test]
fn a_hub_killed_at_any_step_of_any_revision_recovers_the_last_committed_state() {
    let reference = reference();
    for revision in 1..=LAST {
        // A kill at the commit itself leaves the same disk as one just before it. The commit that
        // fails is the next test.
        for step in STEPS.into_iter().filter(|s| *s != Step::SqliteCommit) {
            let context = format!("revision {revision}, {step:?}");
            let f = fixture();
            for earlier in 1..revision {
                apply(&f, earlier).unwrap();
            }
            killed_at(&f, revision, step);

            let last = if commits(step) {
                revision
            } else {
                revision - 1
            };
            match gate(&f).settle_interrupted().unwrap() {
                Some(Settlement::Committed(head)) if commits(step) => {
                    assert_eq!(head.revision, last as u64, "{context}");
                }
                Some(Settlement::Aborted(head)) if !commits(step) => {
                    assert_eq!(head.revision, last as u64, "{context}");
                }
                other => panic!("{context}: unexpected settlement {other:?}"),
            }
            assert_same(&whole(&f), &reference.whole[last], &context);

            // A second start has nothing to settle and changes nothing.
            assert_eq!(gate(&f).settle_interrupted().unwrap(), None, "{context}");
            assert_same(&whole(&f), &reference.whole[last], &context);

            // The same request again, then the rest of the history.
            for (later, expected) in reference.whole.iter().enumerate().skip(revision) {
                assert_eq!(apply(&f, later).unwrap(), later as u64, "{context}");
                assert_same(&whole(&f), expected, &context);
            }
        }
    }
}

/// The commit itself fails, as on a full disk, and SQLite rolls back. The writer lives on and
/// settles its own revision.
#[test]
fn a_failed_commit_of_any_revision_leaves_the_last_committed_state() {
    let reference = reference();
    for revision in 1..=LAST {
        let context = format!("revision {revision}");
        let f = fixture();
        for earlier in 1..revision {
            apply(&f, earlier).unwrap();
        }
        fault::arm(&f.database, Step::SqliteCommit, Mode::Fail);
        let error = apply(&f, revision).unwrap_err();
        assert!(error.0.contains("SqliteCommit"), "{context}: {error}");
        assert_same(&whole(&f), &reference.whole[revision - 1], &context);
        assert_eq!(gate(&f).settle_interrupted().unwrap(), None, "{context}");

        for (later, expected) in reference.whole.iter().enumerate().skip(revision) {
            assert_eq!(apply(&f, later).unwrap(), later as u64, "{context}");
            assert_same(&whole(&f), expected, &context);
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum Restore {
    Normal,
    /// The generation is reserved and the restored image is not in place yet.
    KilledBeforeTheImage,
    /// The restored image is in place and the authority does not say so yet.
    KilledBeforeTheAuthority,
}

/// Restore the package taken at `packaged` after the last revision, onto a volume that was put back
/// empty. Only the restore can bring the history back.
fn restored(packaged: usize, restore: Restore) -> Fixture {
    let f = fixture();
    let packages = f.dir.join("packages");
    let stages = f.dir.join("stages");
    private_dir(&packages);
    private_dir(&stages);
    let volume: [&Path; 1] = [&f.recovery.journal];
    let mut empty = Files::new();
    files(volume[0], &mut empty);
    for revision in 0..=LAST {
        if revision > 0 {
            apply(&f, revision).unwrap();
        }
        if revision == packaged {
            cli(&f, &["snapshot", packages.to_str().unwrap(), "package"]).unwrap();
        }
    }
    put_back(&volume, &empty);
    assert!(history(&f).values().all(Vec::is_empty));
    let package = packages.join("package");
    let (package, stages_text) = (package.to_str().unwrap(), stages.to_str().unwrap());
    cli(&f, &["stage", package, stages_text, "staged"]).unwrap();
    let staged = stages.join("staged").join("staged.sqlite");
    if matches!(restore, Restore::Normal) {
        cli(&f, &["activate", staged.to_str().unwrap()]).unwrap();
        return f;
    }
    {
        let (mut conn, mut witness) = open(&f);
        let ticket = witness.prepare_activation(&mut conn, &staged).unwrap();
        if matches!(restore, Restore::KilledBeforeTheAuthority) {
            let authority = f.recovery.authority.join("authority.json");
            let reserved = std::fs::read(&authority).unwrap();
            drop(witness.publish_activation(conn, ticket).unwrap());
            std::fs::write(&authority, reserved).unwrap();
        }
    }
    assert!(
        cli(&f, &["status"]).is_err(),
        "{restore:?}: served too early"
    );
    cli(&f, &["resume-activation"]).unwrap();
    f
}

#[test]
fn a_restore_finished_or_resumed_brings_back_the_last_committed_history() {
    let reference = reference();
    for packaged in 0..=LAST {
        for restore in [
            Restore::Normal,
            Restore::KilledBeforeTheImage,
            Restore::KilledBeforeTheAuthority,
        ] {
            let context = format!("package of revision {packaged}, {restore:?}");
            let f = restored(packaged, restore);
            {
                let (mut conn, witness) = open(&f);
                let head = witness.read(&mut conn).unwrap();
                let restored = (1, LAST as u64 + 1);
                assert_eq!((head.generation, head.revision), restored, "{context}");
            }
            assert_same(&history(&f), &reference.history[LAST], &context);
        }
    }
}

/// The comparison itself: one changed value or one missing row is seen, in a table the digest
/// covers and in one it does not.
#[test]
fn the_comparison_sees_a_single_changed_value() {
    let f = fixture();
    apply(&f, 1).unwrap();
    let before = whole(&f);
    assert!(before.contains_key("history_changes"));
    for (table, change) in [
        (
            "points",
            "UPDATE points SET altitude = 12.6 WHERE ts_ms = 86400000",
        ),
        ("watch_privacy_gap", "DELETE FROM watch_privacy_gap"),
        (
            "history_changes",
            "UPDATE history_changes SET changes = changes + 1",
        ),
    ] {
        let now = whole(&f);
        Connection::open(&f.database)
            .unwrap()
            .execute_batch(change)
            .unwrap();
        let tables = differing(&whole(&f), &now);
        assert!(tables.iter().any(|name| name == table), "{table}");
    }
}
