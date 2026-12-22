//! A provider or filesystem snapshot restore of the database volume rolls back the database and
//! its journal together. The writer's content-addressed replay records in the deltas root survive
//! it, so the witnessed package, those records and the current authority rebuild the exact
//! current history under the same identity. Synthetic data only.
#![cfg(unix)]

use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};

use hub::api::delete_keys::KeySet;
use hub::cli;
use hub::recovery::witness::{DeletionAuthorisation, Witness};
use hub::recovery::{self, Record, RecordState, TrustedHead};
use hub::store::points::{NewPoint, Source, insert_point};
use rusqlite::Connection;

const DAY: i64 = 86_400_000;
/// Synthetic paired device IDs: the deleting phone and another paired device.
const PHONE_A: &str = "00000000-0000-4000-8000-00000000000a";
const PHONE_B: &str = "00000000-0000-4000-8000-00000000000b";

struct Fixture {
    _scratch: Scratch,
    config: PathBuf,
    database: PathBuf,
    authority: PathBuf,
    journal: PathBuf,
    deltas: PathBuf,
    package: PathBuf,
    stages: PathBuf,
    /// The authority head, logical digest and point keys just before the volume restore.
    head: TrustedHead,
    digest: String,
    points: Vec<(String, i64)>,
}

struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn recovery(config: &Path, command: &[&Path]) -> Result<(), cli::CliError> {
    let mut args = vec![
        OsString::from("--config"),
        config.as_os_str().to_owned(),
        OsString::from("recovery"),
    ];
    args.extend(command.iter().map(|value| value.as_os_str().to_owned()));
    cli::run(&cli::parse(args).unwrap())
}

fn point(device: &str, source: Source, ts_ms: i64, run: Option<&str>) -> NewPoint {
    NewPoint {
        device_id: device.into(),
        ts_ms,
        utc_offset_min: 0,
        lat: 47.5,
        lon: 19.04,
        altitude: None,
        horizontal_accuracy: 5.,
        speed: 1.5,
        course: 90.,
        source,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: run.map(str::to_owned),
    }
}

fn phone(ts_ms: i64) -> NewPoint {
    point("phone-fixture", Source::Phone, ts_ms, None)
}

fn points(conn: &Connection) -> Vec<(String, i64)> {
    let mut stmt = conn
        .prepare("SELECT device_id, ts_ms FROM points ORDER BY device_id, ts_ms")
        .unwrap();
    stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

fn open(f: &Fixture) -> (Connection, Witness) {
    let conn = Connection::open(&f.database).unwrap();
    let witness = Witness::lock(&f.authority, &f.journal, &conn)
        .unwrap()
        .with_records(&f.deltas)
        .unwrap();
    (conn, witness)
}

fn copy_private(from: &Path, to: &Path) {
    fs::copy(from, to).unwrap();
    fs::set_permissions(to, fs::Permissions::from_mode(0o600)).unwrap();
}

/// Enrol, write an import run and take the witnessed package.
fn base() -> (Fixture, PathBuf) {
    let scratch = Scratch(std::env::temp_dir().join(format!(
        "trackex-volume-rollback-{}",
        hub::auth::token::new_uuid()
    )));
    let root = fs::canonicalize(std::env::temp_dir())
        .unwrap()
        .join(scratch.0.file_name().unwrap());
    fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
    let [authority, journal, deltas, output, stages, volume] = [
        "authority",
        "journal",
        "deltas",
        "output",
        "stages",
        "volume",
    ]
    .map(|name| {
        let path = root.join(name);
        fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
        path
    });
    let config = root.join("config.toml");
    let database = journal.join("db.sqlite");
    fs::write(&config, format!(
        "bind = '127.0.0.1:8443'\ndatabase = {database:?}\n[recovery]\nauthority = {authority:?}\njournal = {journal:?}\ndeltas = {deltas:?}\n"
    )).unwrap();
    recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]).unwrap();
    let f = Fixture {
        _scratch: scratch,
        config,
        database,
        authority,
        journal,
        deltas,
        package: output.join("base"),
        stages,
        head: TrustedHead {
            identity: String::new(),
            generation: 0,
            revision: 0,
            committed_hash: String::new(),
            journal_tip: String::new(),
        },
        digest: String::new(),
        points: Vec::new(),
    };

    // An import run exists in the package, so a later run-scoped undo has rows to remove.
    let (mut conn, mut witness) = open(&f);
    witness
        .issue(&mut conn, |tx| {
            for ts in [1_000, 2_000, 3 * DAY + 1_000] {
                insert_point(tx, &point("import", Source::Gpx, ts, Some("run-1"))).unwrap();
            }
            Ok(())
        })
        .unwrap();
    drop(witness);
    drop(conn);
    recovery(
        &f.config,
        &[Path::new("snapshot"), &output, Path::new("base")],
    )
    .unwrap();
    (f, volume)
}

/// Enrol, take a witnessed package, snapshot the database volume (database and journal), run
/// later ingest, day delete and import undo, then restore the old volume.
fn rolled_back() -> Fixture {
    let (mut f, volume) = base();
    // One revision after the package and before the volume snapshot.
    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)])
        .unwrap();
    drop(witness);
    drop(conn);
    let saved_db = volume.join("db.sqlite");
    let saved_journal = volume.join("journal.json");
    copy_private(&f.database, &saved_db);
    copy_private(&f.journal.join("journal.json"), &saved_journal);

    // Later managed writes: ingest, day delete, import undo and more ingest.
    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(
            &mut conn,
            &f.deltas,
            "input-2",
            &[
                phone(2 * DAY + 1),
                point("watch-fixture", Source::Watch, DAY + 5_000, None),
            ],
        )
        .unwrap();
    witness
        .delete_day(&mut conn, "delete-day-1", "1970-01-02")
        .unwrap();
    witness
        .import_undo(
            &mut conn,
            "undo-1",
            &KeySet {
                source: Source::Gpx,
                run: "run-1".into(),
                ts_ms: vec![1_000],
            },
        )
        .unwrap();
    witness
        .accept_input(&mut conn, &f.deltas, "input-3", &[phone(4 * DAY + 1)])
        .unwrap();
    f.head = witness.read(&mut conn).unwrap();
    f.digest = recovery::logical_digest(&conn).unwrap();
    f.points = points(&conn);
    assert_eq!(
        f.points,
        [
            ("import".to_owned(), 2_000),
            ("import".to_owned(), 3 * DAY + 1_000),
            ("phone-fixture".to_owned(), 2 * DAY + 1),
            ("phone-fixture".to_owned(), 4 * DAY + 1),
        ]
    );
    drop(witness);
    drop(conn);

    // The provider restores the old volume: database and journal both go back.
    copy_private(&saved_db, &f.database);
    copy_private(&saved_journal, &f.journal.join("journal.json"));
    assert!(recovery(&f.config, &[Path::new("status")]).is_err());
    f
}

fn stage(f: &Fixture, name: &str) -> Result<(), cli::CliError> {
    recovery(
        &f.config,
        &[Path::new("stage"), &f.package, &f.stages, Path::new(name)],
    )
}

fn record_path(f: &Fixture, hash: &str) -> PathBuf {
    f.deltas.join("records").join(hash)
}

#[test]
fn volume_rollback_restages_and_activates_the_current_history() {
    let f = rolled_back();
    stage(&f, "restored").unwrap();
    // Staging never touches the held active copy or the authority.
    assert!(recovery(&f.config, &[Path::new("status")]).is_err());
    recovery(
        &f.config,
        &[
            Path::new("activate"),
            &f.stages.join("restored/staged.sqlite"),
        ],
    )
    .unwrap();
    recovery(&f.config, &[Path::new("status")]).unwrap();

    let (mut conn, mut witness) = open(&f);
    let head = witness.read(&mut conn).unwrap();
    assert_eq!(head.identity, f.head.identity, "same recovery identity");
    assert_eq!(head.generation, f.head.generation + 1);
    assert_eq!(head.revision, f.head.revision + 1);
    assert_eq!(recovery::logical_digest(&conn).unwrap(), f.digest);
    assert_eq!(points(&conn), f.points, "exact current history");

    // The active journal was rebuilt, and later input is accepted and retained.
    witness
        .accept_input(&mut conn, &f.deltas, "input-4", &[phone(5 * DAY + 1)])
        .unwrap();
    assert_eq!(
        witness
            .input_receipt(&mut conn, "input-3")
            .unwrap()
            .map(|r| r.revision),
        Some(f.head.revision),
        "a receipt from after the volume snapshot still answers"
    );
    let retained = points(&conn);
    assert!(retained.contains(&("phone-fixture".to_owned(), 4 * DAY + 1)));
    assert!(retained.contains(&("phone-fixture".to_owned(), 5 * DAY + 1)));
    drop(witness);
    drop(conn);
    recovery(&f.config, &[Path::new("status")]).unwrap();
}

#[test]
fn a_missing_replay_record_holds_staging() {
    let f = rolled_back();
    fs::remove_file(record_path(&f, &f.head.committed_hash)).unwrap();
    let error = stage(&f, "missing").unwrap_err();
    assert!(error.to_string().contains("missing"), "{error}");
    assert!(!f.stages.join("missing").exists());
}

#[test]
fn a_tampered_replay_record_holds_staging() {
    let f = rolled_back();
    let path = record_path(&f, &f.head.committed_hash);
    let mut record: Record = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    record.digest = "0".repeat(64);
    fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
    let error = stage(&f, "tampered").unwrap_err();
    assert!(error.to_string().contains("does not match"), "{error}");
    assert!(!f.stages.join("tampered").exists());
}

#[test]
fn a_replay_record_beyond_the_head_holds_staging() {
    let f = rolled_back();
    let beyond = Record {
        identity: f.head.identity.clone(),
        generation: f.head.generation,
        revision: f.head.revision + 1,
        predecessor: Some(f.head.committed_hash.clone()),
        digest: "1".repeat(64),
        state: RecordState::Prepared,
        receipt: None,
        deletion_receipt: None,
        input_receipt: None,
        migration_receipt: None,
    };
    let path = record_path(&f, &recovery::record_hash(&beyond));
    fs::write(&path, serde_json::to_vec(&beyond).unwrap()).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let error = stage(&f, "beyond").unwrap_err();
    assert!(error.to_string().contains("beyond"), "{error}");
    assert!(!f.stages.join("beyond").exists());
}

#[test]
fn a_tampered_replica_already_in_the_rolled_back_journal_holds_staging() {
    let f = rolled_back();
    // The genesis record is in the rolled-back journal's verified prefix, so the chain never
    // needs the replica; it must still match its name.
    let journal: recovery::Journal =
        serde_json::from_slice(&fs::read(f.journal.join("journal.json")).unwrap()).unwrap();
    let genesis = recovery::record_hash(&journal.records[0]);
    let path = record_path(&f, &genesis);
    let mut record: Record = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    record.digest = "0".repeat(64);
    fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
    let error = stage(&f, "tampered-prefix").unwrap_err();
    assert!(error.to_string().contains("does not match"), "{error}");
    assert!(!f.stages.join("tampered-prefix").exists());
}

fn copy_tree(from: &Path, to: &Path) {
    fs::DirBuilder::new().mode(0o700).create(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            copy_private(&entry.path(), &target);
        }
    }
}

#[test]
fn an_authority_and_store_older_than_the_journal_hold_staging() {
    let (f, volume) = base();
    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)])
        .unwrap();
    drop(witness);
    drop(conn);
    // Back up the authority and the deltas root (with its records) before the deletion.
    let saved_authority = volume.join("authority.json");
    let saved_deltas = volume.join("deltas");
    copy_private(&f.authority.join("authority.json"), &saved_authority);
    copy_tree(&f.deltas, &saved_deltas);

    let (mut conn, mut witness) = open(&f);
    witness
        .delete_day(&mut conn, "delete-day-1", "1970-01-02")
        .unwrap();
    assert!(!points(&conn).contains(&("phone-fixture".to_owned(), DAY + 1)));
    drop(witness);
    drop(conn);

    // The authority and deltas come back from before the settled deletion; the journal and
    // database keep it.
    copy_private(&saved_authority, &f.authority.join("authority.json"));
    fs::remove_dir_all(&f.deltas).unwrap();
    copy_tree(&saved_deltas, &f.deltas);
    let error = stage(&f, "older-authority").unwrap_err();
    assert!(
        error.to_string().contains("beyond the authority head"),
        "{error}"
    );
    assert!(!f.stages.join("older-authority").exists());

    // A journal that cannot be read may hold the same evidence, so it must not count as missing.
    let journal = f.journal.join("journal.json");
    let evidence = fs::read(&journal).unwrap();
    fs::set_permissions(&journal, fs::Permissions::from_mode(0o644)).unwrap();
    let error = stage(&f, "unreadable-journal").unwrap_err();
    assert!(error.to_string().contains("unreadable"), "{error}");
    assert!(!f.stages.join("unreadable-journal").exists());
    assert_eq!(fs::read(&journal).unwrap(), evidence);
}

/// H3: a day delete authorised at an older revision keeps another writer's later fix and removes
/// the listed own batch. After a volume rollback the staged history reproduces that exact result
/// from the recorded removals, not by rerunning the predicate.
#[test]
fn an_authorised_delete_restages_exactly_after_a_volume_rollback() {
    let (mut f, volume) = base();
    let (mut conn, mut witness) = open(&f);
    let authorised = witness
        .accept_input(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)])
        .unwrap()
        .revision;
    drop(witness);
    drop(conn);
    let saved_db = volume.join("db.sqlite");
    let saved_journal = volume.join("journal.json");
    copy_private(&f.database, &saved_db);
    copy_private(&f.journal.join("journal.json"), &saved_journal);

    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(
            &mut conn,
            &f.deltas,
            "input-other",
            &[point("watch-fixture", Source::Watch, DAY + 5_000, None)],
        )
        .unwrap();
    witness
        .accept_input_from(
            &mut conn,
            &f.deltas,
            "input-own",
            &[phone(DAY + 9_000)],
            PHONE_A,
        )
        .unwrap();
    let authorisation =
        DeletionAuthorisation::new(authorised, vec!["input-own".to_owned()], PHONE_A).unwrap();
    let receipt = witness
        .delete_day_authorised(&mut conn, "delete-day-1", "1970-01-02", &authorisation)
        .unwrap();
    assert_eq!(receipt.cutoff, authorised + 2);
    assert_eq!(receipt.removed.len(), 2);
    witness
        .accept_input(&mut conn, &f.deltas, "input-3", &[phone(4 * DAY + 1)])
        .unwrap();
    f.head = witness.read(&mut conn).unwrap();
    f.digest = recovery::logical_digest(&conn).unwrap();
    f.points = points(&conn);
    assert_eq!(
        f.points,
        [
            ("import".to_owned(), 1_000),
            ("import".to_owned(), 2_000),
            ("import".to_owned(), 3 * DAY + 1_000),
            ("phone-fixture".to_owned(), 4 * DAY + 1),
            ("watch-fixture".to_owned(), DAY + 5_000),
        ]
    );
    // Same ID and authorisation: the original receipt, not a second application.
    assert_eq!(
        witness
            .delete_day_authorised(&mut conn, "delete-day-1", "1970-01-02", &authorisation)
            .unwrap(),
        receipt
    );
    drop(witness);
    drop(conn);

    copy_private(&saved_db, &f.database);
    copy_private(&saved_journal, &f.journal.join("journal.json"));
    assert!(recovery(&f.config, &[Path::new("status")]).is_err());
    stage(&f, "restored").unwrap();
    let staged = Connection::open(f.stages.join("restored/staged.sqlite")).unwrap();
    assert_eq!(recovery::logical_digest(&staged).unwrap(), f.digest);
    assert_eq!(points(&staged), f.points, "exact authorised result");
}

fn changed(result: Result<recovery::DeletionReceipt, hub::recovery::witness::Error>) {
    let error = result.unwrap_err();
    assert_eq!(error.0, hub::recovery::witness::HISTORY_CHANGED, "{error}");
}

/// H3: a listed own operation counts only when the deleting device submitted it. Another paired
/// device's batch, or one with no recorded submitter, refuses the whole request and removes
/// nothing; without the listing the other writer's later point survives the predicate.
#[test]
fn an_authorised_delete_honours_only_the_deleting_devices_operations() {
    let (f, _volume) = base();
    let (mut conn, mut witness) = open(&f);
    let authorised = witness
        .accept_input_from(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)], PHONE_A)
        .unwrap()
        .revision;
    witness
        .accept_input_from(
            &mut conn,
            &f.deltas,
            "input-b",
            &[point("watch-fixture", Source::Watch, DAY + 5_000, None)],
            PHONE_B,
        )
        .unwrap();
    witness
        .accept_input(&mut conn, &f.deltas, "input-offline", &[phone(DAY + 7_000)])
        .unwrap();
    let before = points(&conn);
    for listed in ["input-b", "input-offline"] {
        let authorisation =
            DeletionAuthorisation::new(authorised, vec![listed.to_owned()], PHONE_A).unwrap();
        changed(witness.delete_day_authorised(
            &mut conn,
            "delete-day-1",
            "1970-01-02",
            &authorisation,
        ));
        assert_eq!(points(&conn), before, "{listed}: nothing removed");
    }
    // The submitting device may list its own batch.
    let authorisation =
        DeletionAuthorisation::new(authorised, vec!["input-b".to_owned()], PHONE_B).unwrap();
    let receipt = witness
        .delete_day_authorised(&mut conn, "delete-day-2", "1970-01-02", &authorisation)
        .unwrap();
    assert_eq!(receipt.removed.len(), 2, "the fix at R and B's own batch");
    assert!(
        points(&conn).contains(&("phone-fixture".to_owned(), DAY + 7_000)),
        "later input nobody listed survives"
    );
    assert!(!points(&conn).contains(&("watch-fixture".to_owned(), DAY + 5_000)));
}

/// H3: the authorised revision itself must lie in the current identity and generation. After a
/// restore activates a new generation, a revision from the previous generation is refused even
/// though it is behind the head, and the activation revision itself is accepted.
#[test]
fn an_authorised_delete_refuses_a_revision_from_an_earlier_generation() {
    let f = rolled_back();
    stage(&f, "restored").unwrap();
    recovery(
        &f.config,
        &[
            Path::new("activate"),
            &f.stages.join("restored/staged.sqlite"),
        ],
    )
    .unwrap();
    let (mut conn, mut witness) = open(&f);
    let activated = witness.read(&mut conn).unwrap();
    assert_eq!(activated.generation, f.head.generation + 1);
    witness
        .accept_input_from(
            &mut conn,
            &f.deltas,
            "input-4",
            &[phone(4 * DAY + 2)],
            PHONE_A,
        )
        .unwrap();
    let before = points(&conn);
    for revision in [f.head.revision, f.head.revision - 1] {
        let authorisation = DeletionAuthorisation::new(revision, Vec::new(), PHONE_A).unwrap();
        changed(witness.delete_day_authorised(
            &mut conn,
            "delete-day-old",
            "1970-01-05",
            &authorisation,
        ));
    }
    assert_eq!(points(&conn), before, "nothing removed");
    let authorisation =
        DeletionAuthorisation::new(activated.revision, Vec::new(), PHONE_A).unwrap();
    let receipt = witness
        .delete_day_authorised(&mut conn, "delete-day-new", "1970-01-05", &authorisation)
        .unwrap();
    assert_eq!(
        receipt.removed.len(),
        1,
        "input-4 came after the authorised revision"
    );
    assert!(points(&conn).contains(&("phone-fixture".to_owned(), 4 * DAY + 2)));
}

/// HUB-10 (review 1209): the database volume and the authority restored together to an earlier
/// checkpoint agree with each other, but the surviving replay record store proves later settled
/// history (here a day deletion). Serving and the offline proof must hold, not serve the stale
/// history; and a serving proof cached before a newer record appears must notice it.
#[test]
fn a_checkpoint_older_than_the_record_store_holds_serving() {
    use hub::recovery::witness::ProofCache;
    use std::sync::Arc;

    let (f, volume) = base();
    let saved = |from: &Path, name: &str| {
        let to = volume.join(name);
        copy_private(from, &to);
        to
    };
    let saved_db = saved(&f.database, "db.sqlite");
    let saved_journal = saved(&f.journal.join("journal.json"), "journal.json");
    let saved_authority = saved(&f.authority.join("authority.json"), "authority.json");

    // A serving proof at the checkpoint is admitted and cached.
    let cache = Arc::new(ProofCache::default());
    let serve = |cache: &Arc<ProofCache>| {
        let mut conn = Connection::open(&f.database).unwrap();
        let witness = Witness::lock_cached(&f.authority, &f.journal, &conn, Arc::clone(cache))
            .unwrap()
            .with_records(&f.deltas)
            .unwrap();
        witness.read(&mut conn).map_err(|e| e.to_string())
    };
    serve(&cache).unwrap();

    // Later settled history: an upload, then the owner deletes that day.
    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)])
        .unwrap();
    witness
        .delete_day(&mut conn, "delete-day-1", "1970-01-01")
        .unwrap();
    drop(witness);
    drop(conn);

    // Database, journal and authority all go back to the checkpoint; the store survives.
    copy_private(&saved_db, &f.database);
    copy_private(&saved_journal, &f.journal.join("journal.json"));
    copy_private(&saved_authority, &f.authority.join("authority.json"));
    assert!(recovery(&f.config, &[Path::new("status")]).is_err());
    for _ in 0..2 {
        let error = serve(&cache).unwrap_err();
        assert!(error.contains("beyond"), "{error}");
    }
    let fresh = serve(&Arc::new(ProofCache::default())).unwrap_err();
    assert!(fresh.contains("beyond"), "{fresh}");
}

/// HUB-10 (check 1209-3b): the serving proof cache reused a directory mtime as the record store's
/// stamp. On a coarse-time filesystem or after a backward clock step a new record can leave that
/// mtime unchanged, as can an in-place restore that preserves it; the warm proof then admitted a
/// rolled-back head while newer evidence survived. The stamp must change with every new record.
#[test]
fn a_record_store_with_a_reused_directory_time_still_holds_a_rollback() {
    use hub::recovery::witness::ProofCache;
    use std::sync::Arc;
    use std::time::{Duration, SystemTime};

    let (f, volume) = base();
    let saved = |from: &Path, name: &str| {
        let to = volume.join(name);
        copy_private(from, &to);
        to
    };
    let saved_db = saved(&f.database, "db.sqlite");
    let saved_journal = saved(&f.journal.join("journal.json"), "journal.json");
    let saved_authority = saved(&f.authority.join("authority.json"), "authority.json");
    let records = f.deltas.join("records");
    let stamp = SystemTime::now() - Duration::from_secs(100);
    let set_time = || {
        fs::File::open(&records)
            .unwrap()
            .set_modified(stamp)
            .unwrap();
    };
    set_time();

    let cache = Arc::new(ProofCache::default());
    let serve = |cache: &Arc<ProofCache>| {
        let mut conn = Connection::open(&f.database).unwrap();
        let witness = Witness::lock_cached(&f.authority, &f.journal, &conn, Arc::clone(cache))
            .unwrap()
            .with_records(&f.deltas)
            .unwrap();
        witness.read(&mut conn).map_err(|e| e.to_string())
    };
    serve(&cache).unwrap();

    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)])
        .unwrap();
    witness
        .delete_day(&mut conn, "delete-day-1", "1970-01-01")
        .unwrap();
    drop(witness);
    drop(conn);

    // Everything but the store goes back, and the store directory keeps its earlier time.
    copy_private(&saved_db, &f.database);
    copy_private(&saved_journal, &f.journal.join("journal.json"));
    copy_private(&saved_authority, &f.authority.join("authority.json"));
    set_time();
    let error = serve(&cache).unwrap_err();
    assert!(error.contains("beyond"), "{error}");
}

/// A record that cannot be read holds the proof, but the serving cache must not remember
/// that: once the record is repaired, the same process proves again without a restart.
#[test]
fn a_serving_proof_recovers_once_an_unreadable_record_is_repaired() {
    use hub::recovery::witness::ProofCache;
    use std::sync::Arc;

    let (f, _volume) = base();
    let cache = Arc::new(ProofCache::default());
    let serve = || {
        let mut conn = Connection::open(&f.database).unwrap();
        let witness = Witness::lock_cached(&f.authority, &f.journal, &conn, Arc::clone(&cache))
            .unwrap()
            .with_records(&f.deltas)
            .unwrap();
        witness.read(&mut conn).map_err(|e| e.to_string())
    };
    serve().unwrap();

    let (mut conn, mut witness) = open(&f);
    witness
        .accept_input(&mut conn, &f.deltas, "input-1", &[phone(DAY + 1)])
        .unwrap();
    let head = witness.read(&mut conn).unwrap();
    drop(witness);
    drop(conn);

    let record = record_path(&f, &head.committed_hash);
    fs::set_permissions(&record, fs::Permissions::from_mode(0o644)).unwrap();
    for _ in 0..2 {
        let error = serve().unwrap_err();
        assert!(error.contains("unreadable"), "{error}");
    }
    fs::set_permissions(&record, fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(serve().unwrap(), head);
}
