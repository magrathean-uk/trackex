//! The database volume is lost while a revision or a restore is unsettled, and an older copy of it
//! is put back. The witnessed package, the authority and the deltas root must still lead back to a
//! serving hub. Also the copy an activation leaves when it fails. Synthetic history only.

use std::path::PathBuf;

use rusqlite::Connection;

use super::crash_tests::{Fixture, STEPS, cli, fixture, gate, point_times, private_dir};
use super::witness::Witness;
use super::witness::fault::{self, Mode, Step};
use crate::store::points::{NewPoint, Source};

const DAY: i64 = 86_400_000;

fn phone(ts_ms: i64) -> NewPoint {
    NewPoint {
        device_id: "phone-synthetic".into(),
        ts_ms,
        utc_offset_min: 0,
        lat: 47.5,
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

fn accept(f: &Fixture, operation: &str, ts_ms: i64) -> Result<u64, String> {
    let (mut conn, mut witness) = open(f);
    witness
        .accept_input(&mut conn, &f.recovery.deltas, operation, &[phone(ts_ms)])
        .map(|receipt| receipt.revision)
        .map_err(|error| error.to_string())
}

/// The hub with a witnessed package taken at revision 0.
fn packaged() -> (Fixture, PathBuf) {
    let f = fixture();
    let packages = f.dir.join("packages");
    private_dir(&packages);
    private_dir(&f.dir.join("stages"));
    cli(&f, &["snapshot", packages.to_str().unwrap(), "base"]).unwrap();
    (f, packages.join("base"))
}

/// The database and the working journal of a stopped hub.
struct Volume {
    database: Vec<u8>,
    journal: Vec<u8>,
}

fn journal(f: &Fixture) -> PathBuf {
    f.recovery.journal.join("journal.json")
}

fn save(f: &Fixture) -> Volume {
    Volume {
        database: std::fs::read(&f.database).unwrap(),
        journal: std::fs::read(journal(f)).unwrap(),
    }
}

/// Lose what the volume holds now and put the older copy back.
fn put_back(f: &Fixture, volume: &Volume) {
    for entry in std::fs::read_dir(&f.recovery.journal).unwrap() {
        let path = entry.unwrap().path();
        if path != f.database && path != journal(f) {
            std::fs::remove_file(path).unwrap();
        }
    }
    std::fs::write(&f.database, &volume.database).unwrap();
    std::fs::write(journal(f), &volume.journal).unwrap();
}

fn stage(
    f: &Fixture,
    package: &std::path::Path,
    name: &str,
) -> Result<PathBuf, crate::cli::CliError> {
    let stages = f.dir.join("stages");
    cli(
        f,
        &[
            "stage",
            package.to_str().unwrap(),
            stages.to_str().unwrap(),
            name,
        ],
    )?;
    Ok(stages.join(name).join("staged.sqlite"))
}

fn restore(f: &Fixture, package: &std::path::Path, name: &str) {
    let staged = stage(f, package, name).unwrap();
    cli(f, &["activate", staged.to_str().unwrap()]).unwrap();
    cli(f, &["status"]).unwrap();
}

#[test]
fn a_volume_lost_at_any_step_of_an_upload_is_restored_with_that_upload() {
    for step in STEPS {
        let (f, package) = packaged();
        let volume = save(&f);
        accept(&f, "input-settled", DAY + 1).unwrap();
        fault::arm(&f.database, step, Mode::Crash);
        accept(&f, "input-interrupted", 2 * DAY + 1).unwrap_err();
        put_back(&f, &volume);

        // The rolled-back volume alone proves nothing.
        for command in ["status", "settle", "abort-prepare"] {
            assert!(cli(&f, &[command]).is_err(), "{step:?}: {command}");
        }
        restore(&f, &package, "restored");
        assert_eq!(point_times(&f), [DAY + 1, 2 * DAY + 1], "{step:?}");
        let (mut conn, witness) = open(&f);
        let head = witness.read(&mut conn).unwrap();
        assert_eq!((head.generation, head.revision), (1, 3), "{step:?}");
        // The phone asks for the outcome it never heard and gets its receipt.
        let receipt = witness.input_receipt(&mut conn, "input-interrupted");
        assert_eq!(receipt.unwrap().map(|r| r.revision), Some(2), "{step:?}");
        drop((witness, conn));
        assert_eq!(accept(&f, "input-later", 3 * DAY + 1), Ok(4), "{step:?}");
    }
}

/// A deletion was committed and published when the volume died, and the copy put back is from just
/// before it. That copy must not pass for a hub the deletion never reached.
#[test]
fn a_deletion_committed_on_a_lost_volume_is_not_aborted() {
    let (f, package) = packaged();
    accept(&f, "input-settled", DAY + 1).unwrap();
    let volume = save(&f);
    fault::arm(&f.database, Step::BeforeSettledAuthority, Mode::Crash);
    {
        let (mut conn, mut witness) = open(&f);
        witness
            .delete_day(&mut conn, "delete-interrupted", "1970-01-02")
            .unwrap_err();
    }
    put_back(&f, &volume);
    let error = gate(&f).settle_interrupted().unwrap_err();
    assert!(error.contains("no longer here"), "{error}");
    restore(&f, &package, "restored");
    assert_eq!(
        point_times(&f),
        Vec::<i64>::new(),
        "the deleted day is back"
    );
}

/// A revision that recorded no effects cannot be replayed, so the restore leaves it out.
#[test]
fn a_revision_that_cannot_be_replayed_is_left_out() {
    let (f, package) = packaged();
    let volume = save(&f);
    fault::arm(&f.database, Step::BeforeJournalCommit, Mode::Crash);
    {
        let (mut conn, mut witness) = open(&f);
        witness
            .issue(&mut conn, |tx| {
                tx.execute(
                    "INSERT INTO deleted_keys VALUES ('synthetic', 7, 'phone')",
                    [],
                )?;
                Ok(())
            })
            .unwrap_err();
    }
    put_back(&f, &volume);
    restore(&f, &package, "restored");
    let (mut conn, witness) = open(&f);
    let head = witness.read(&mut conn).unwrap();
    assert_eq!((head.generation, head.revision), (1, 1));
    let keys: i64 = conn
        .query_row("SELECT count(*) FROM deleted_keys", [], |row| row.get(0))
        .unwrap();
    assert_eq!(keys, 0);
}

/// A restore reserved its generation and the volume with its image was lost, before the image was
/// published or after. The next restore works and never takes that generation again.
#[test]
fn a_restore_lost_with_its_volume_is_replaced_under_a_new_generation() {
    for published in [false, true] {
        let (f, package) = packaged();
        accept(&f, "input-settled", DAY + 1).unwrap();
        let volume = save(&f);
        let staged = stage(&f, &package, "first").unwrap();
        {
            let (mut conn, mut witness) = open(&f);
            let ticket = witness.prepare_activation(&mut conn, &staged).unwrap();
            drop((conn, witness));
            // While the reserved image is there, the restore is finished and not replaced.
            let error = stage(&f, &package, "too-early").unwrap_err();
            assert!(
                error.0.contains("resume-activation"),
                "the refusal to replace a reserved image must name resume-activation"
            );
            if published {
                let authority = f.recovery.authority.join("authority.json");
                let reserved = std::fs::read(&authority).unwrap();
                let (conn, mut witness) = open(&f);
                drop(witness.publish_activation(conn, ticket).unwrap());
                std::fs::write(&authority, reserved).unwrap();
            }
        }
        put_back(&f, &volume);
        assert!(cli(&f, &["resume-activation"]).is_err());

        restore(&f, &package, "second");
        let (mut conn, witness) = open(&f);
        let head = witness.read(&mut conn).unwrap();
        assert_eq!((head.generation, head.revision), (2, 3), "{published}");
        assert_eq!(point_times(&f), [DAY + 1], "{published}");
    }
}

/// The private copies of a stage that activations left beside the database.
fn activation_copies(f: &Fixture) -> Vec<PathBuf> {
    std::fs::read_dir(&f.recovery.journal)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            let name = path.file_name().unwrap().to_str().unwrap();
            name.starts_with(".trackex-activation-") && name.ends_with(".sqlite")
        })
        .collect()
}

/// An activation fails while the authority cannot be read. The authority may name the copy it made,
/// so the copy stays; the next activation sees that nothing does and removes it.
#[test]
fn a_failed_activation_keeps_its_copy_while_the_authority_cannot_be_read() {
    let (f, package) = packaged();
    let staged = stage(&f, &package, "staged").unwrap();
    let authority = f.recovery.authority.join("authority.json");
    let aside = f.recovery.authority.join("aside.json");
    let (mut conn, mut witness) = open(&f);
    let reached = fault::pause(&f.database, Step::BeforeReservation);
    let refused = std::thread::scope(|scope| {
        scope.spawn(|| {
            reached.wait();
            std::fs::rename(&authority, &aside).unwrap();
            reached.wait();
        });
        witness.prepare_activation(&mut conn, &staged).is_err()
    });
    assert!(refused, "reserved without an authority");
    let left = activation_copies(&f);
    assert_eq!(left.len(), 1, "the copy may be the reserved one");

    std::fs::rename(&aside, &authority).unwrap();
    witness.prepare_activation(&mut conn, &staged).unwrap();
    let reserved = activation_copies(&f);
    assert_eq!(reserved.len(), 1, "the abandoned copy was left behind");
    assert_ne!(reserved, left);
}
