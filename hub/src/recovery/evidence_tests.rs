//! What the owner is told when evidence is missing from the deltas root, and what pruning removes.
//! Synthetic history only.

use std::path::PathBuf;

use rusqlite::Connection;

use super::crash_tests::{Fixture, cli, fixture, gate, private_dir};
use super::witness::{DeletionAuthorisation, HISTORY_CHANGED, Witness};
use crate::store::points::{NewPoint, Source};

const DAY: i64 = 86_400_000;
const PHONE: &str = "00000000-0000-4000-8000-00000000000a";
/// A synthetic latitude no other fix here has, so a file that holds it can be found.
const DELETED_LAT: f64 = 12.345_678_9;

fn point(ts_ms: i64, lat: f64) -> NewPoint {
    NewPoint {
        device_id: "phone-synthetic".into(),
        ts_ms,
        utc_offset_min: 0,
        lat,
        lon: 19.04,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 1.5,
        course: 90.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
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

fn snapshot(f: &Fixture, name: &str) -> PathBuf {
    let packages = f.dir.join("packages");
    private_dir(&packages);
    cli(f, &["snapshot", packages.to_str().unwrap(), name]).unwrap();
    packages.join(name)
}

fn stage(f: &Fixture, package: &std::path::Path, name: &str) -> Result<(), crate::cli::CliError> {
    let stages = f.dir.join("stages");
    private_dir(&stages);
    let (package, stages) = (package.to_str().unwrap(), stages.to_str().unwrap());
    cli(f, &["stage", package, stages, name])
}

/// The files directly in the deltas root.
fn files(f: &Fixture) -> Vec<PathBuf> {
    std::fs::read_dir(&f.recovery.deltas)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.is_file())
        .collect()
}

#[test]
fn missing_records_and_deltas_are_reported_and_the_hub_still_serves() {
    let f = fixture();
    snapshot(&f, "base");
    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, &f.recovery.deltas, "input-1", &[point(1, 47.5)])
        .unwrap();
    assert_eq!(witness.replay_gaps().unwrap(), Vec::<String>::new());

    std::fs::remove_dir_all(f.recovery.deltas.join("records")).unwrap();
    let gaps = witness.replay_gaps().unwrap();
    assert_eq!(gaps.len(), 1, "{gaps:?}");
    assert!(gaps[0].starts_with("3 of 3 replay records"), "{gaps:?}");
    for file in files(&f) {
        std::fs::remove_file(file).unwrap();
    }
    let gaps = witness.replay_gaps().unwrap();
    assert_eq!(gaps.len(), 2, "{gaps:?}");
    assert!(gaps[1].contains("before revision 1 "), "{gaps:?}");
    drop((witness, conn));
    gate(&f).open_check().unwrap();

    // The snapshot the warning asks for completes the records and is a package that needs no
    // earlier delta.
    let package = snapshot(&f, "after-loss");
    stage(&f, &package, "staged").unwrap();
    let (_conn, witness) = open(&f);
    assert_eq!(witness.replay_gaps().unwrap().len(), 1);
}

#[test]
fn pruning_removes_deleted_coordinates_and_keeps_what_newer_packages_need() {
    let f = fixture();
    let base = snapshot(&f, "base");
    let first = [point(DAY + 1, DELETED_LAT)];
    let (mut conn, mut witness) = open(&f);
    let deltas = &f.recovery.deltas;
    let accepted = witness
        .accept_input(&mut conn, deltas, "input-1", &first)
        .unwrap();
    witness
        .accept_input(&mut conn, deltas, "input-2", &[point(2 * DAY + 1, 47.5)])
        .unwrap();
    witness
        .delete_day(&mut conn, "delete-1", "1970-01-02")
        .unwrap();
    drop((witness, conn));
    let package = snapshot(&f, "after-deletion");
    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, deltas, "input-3", &[point(3 * DAY + 1, 47.6)])
        .unwrap();
    drop((witness, conn));
    // A write killed before its rename.
    std::fs::write(
        deltas.join(format!(".{}-killed", "a".repeat(64))),
        b"points",
    )
    .unwrap();
    let holds_deleted = || {
        files(&f).iter().any(|path| {
            String::from_utf8_lossy(&std::fs::read(path).unwrap())
                .contains(&DELETED_LAT.to_string())
        })
    };
    assert!(holds_deleted());

    cli(&f, &["prune-deltas", package.to_str().unwrap()]).unwrap();
    assert!(!holds_deleted());
    // The delta of input-3 and the mark that says what was pruned.
    assert_eq!(files(&f).len(), 2, "{:?}", files(&f));

    // Not a loss, and the pruned batch still gets its receipt on a retry.
    let (mut conn, mut witness) = open(&f);
    assert_eq!(witness.replay_gaps().unwrap(), Vec::<String>::new());
    assert_eq!(
        witness
            .accept_input(&mut conn, deltas, "input-1", &first)
            .unwrap(),
        accepted
    );
    // A deletion authorised before a pruned batch cannot tell what came later: the phone is asked
    // to look again.
    let authorisation = DeletionAuthorisation::new(1, Vec::new(), PHONE).unwrap();
    let error = witness
        .delete_day_authorised(&mut conn, "delete-2", "1970-01-03", &authorisation)
        .unwrap_err();
    assert_eq!(error.0, HISTORY_CHANGED);
    drop((witness, conn));

    stage(&f, &package, "from-newer").unwrap();
    assert!(stage(&f, &base, "from-older").is_err());
}

/// Batches that add nothing share one content-addressed file. It is one missing file however many
/// inputs refer to it, and the cutoff stays the last of them.
#[test]
fn a_shared_missing_delta_is_counted_once_across_the_pruning_boundary() {
    let f = fixture();
    let (mut conn, mut witness) = open(&f);
    let deltas = &f.recovery.deltas;
    let same = [point(1, 47.5)];
    witness
        .accept_input(&mut conn, deltas, "input-1", &same)
        .unwrap();
    let shared = witness
        .accept_input(&mut conn, deltas, "input-2", &same)
        .unwrap()
        .delta_digest;
    drop((witness, conn));
    let package = snapshot(&f, "base");
    let (mut conn, mut witness) = open(&f);
    for id in ["input-3", "input-4"] {
        let receipt = witness.accept_input(&mut conn, deltas, id, &same).unwrap();
        assert_eq!(receipt.delta_digest, shared);
    }
    drop((witness, conn));
    cli(&f, &["prune-deltas", package.to_str().unwrap()]).unwrap();

    let (mut conn, mut witness) = open(&f);
    let other = witness
        .accept_input(&mut conn, deltas, "input-5", &[point(2, 47.6)])
        .unwrap()
        .delta_digest;
    assert_eq!(witness.replay_gaps().unwrap(), Vec::<String>::new());

    // Revisions 2 to 4 share the file; revision 2 is on the pruned side of the package.
    std::fs::remove_file(deltas.join(&shared)).unwrap();
    let gaps = witness.replay_gaps().unwrap();
    assert_eq!(gaps.len(), 1, "{gaps:?}");
    assert!(gaps[0].starts_with("1 accepted input files"), "{gaps:?}");
    assert!(gaps[0].contains("before revision 4 "), "{gaps:?}");

    std::fs::remove_file(deltas.join(&other)).unwrap();
    let gaps = witness.replay_gaps().unwrap();
    assert_eq!(gaps.len(), 1, "{gaps:?}");
    assert!(gaps[0].starts_with("2 accepted input files"), "{gaps:?}");
    assert!(gaps[0].contains("before revision 5 "), "{gaps:?}");
}

/// A stage killed on its way leaves a private copy of the history that only its name gives away.
#[test]
fn stages_left_by_a_killed_run_are_named() {
    let f = fixture();
    let stages = f.dir.join("stages");
    private_dir(&stages.join(".replay-killed"));
    private_dir(&stages.join("finished"));
    std::fs::write(stages.join(".replay-file"), b"").unwrap();
    assert_eq!(
        super::replay::abandoned_stages(&stages),
        [stages.join(".replay-killed")]
    );
}
