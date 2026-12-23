//! In-place schema upgrade of a managed hub (FIX-DEC-HUB-M3): `trackex-hub migrate` under
//! `[recovery]` proves the history, runs the pending migrations as one witnessed revision and keeps
//! the identity, generation and pairings. Synthetic history only.

use std::ffi::OsString;

use axum::http::StatusCode;
use rusqlite::{Connection, OptionalExtension};

use super::crash_tests::{
    FIRST, Fixture, NOW, SECOND, STEPS, app, cli, client, commits, fixture, gate, ingest,
    point_times, private_dir, send, states,
};
use super::witness::fault::{self, Mode, Step};
use super::witness::{Settlement, Witness};
use super::{Held, Journal, MigrationReceipt, TrustedHead, logical_digest, record_hash};
use crate::store::migrations::{self, DigestRule};

pub(super) const PREVIOUS: u32 = migrations::LATEST - 1;

fn schema(conn: &Connection) -> Vec<(String, String, Option<String>)> {
    let mut statement = conn
        .prepare("SELECT type, name, sql FROM main.sqlite_schema ORDER BY type, name")
        .unwrap();
    statement
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

/// Model the previous release's database: remove every schema object the newest migration
/// created and rewind `user_version`, then check the result is exactly a database built with the
/// previous release's migrations. This works while the newest migration changes no digested row, so
/// that the witnessed marker and digest still bind. The upgrade from the schema hub 1.0.1 shipped is
/// tested in `digest_tests`.
pub(super) fn model_previous_schema(database: &std::path::Path) {
    let mut reference = Connection::open_in_memory().unwrap();
    let tx = reference.transaction().unwrap();
    for sql in &migrations::MIGRATIONS[..PREVIOUS as usize] {
        tx.execute_batch(sql).unwrap();
    }
    tx.commit().unwrap();
    let expected = schema(&reference);
    let conn = Connection::open(database).unwrap();
    for (kind, name, sql) in schema(&conn) {
        if kind == "trigger" && !expected.iter().any(|(_, n, _)| *n == name) {
            conn.execute_batch(&format!("DROP TRIGGER {name}")).unwrap();
        }
        // An index without its own SQL belongs to a table's key and goes with the table.
        if kind == "index" && sql.is_some() && !expected.iter().any(|(_, n, _)| *n == name) {
            conn.execute_batch(&format!("DROP INDEX {name}")).unwrap();
        }
    }
    for (kind, name, _) in schema(&conn) {
        if kind == "table" && !expected.iter().any(|(_, n, _)| *n == name) {
            conn.execute_batch(&format!("DROP TABLE {name}")).unwrap();
        }
    }
    conn.pragma_update(None, "user_version", PREVIOUS).unwrap();
    assert_eq!(
        schema(&conn),
        expected,
        "the previous schema is no longer modelled by removing the newest migration's objects"
    );
}

fn user_version(f: &Fixture) -> u32 {
    let conn = Connection::open(&f.database).unwrap();
    migrations::version(&conn).unwrap()
}

/// `trackex-hub migrate` on the fixture's managed config, with a free loopback port.
fn migrate(f: &Fixture) -> Result<(), crate::cli::CliError> {
    let config = config(f);
    crate::cli::run(
        &crate::cli::parse(vec![
            OsString::from("--config"),
            config.into_os_string(),
            OsString::from("migrate"),
        ])
        .unwrap(),
    )
}

fn config(f: &Fixture) -> std::path::PathBuf {
    let config = f.dir.join("config.toml");
    if !config.exists() {
        // A configuration cannot name port 0, so take a free port and release it for `migrate`.
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        std::fs::write(
            &config,
            format!(
                "bind = '127.0.0.1:{port}'\ndatabase = {:?}\n[recovery]\nauthority = {:?}\njournal = {:?}\ndeltas = {:?}\n",
                f.database, f.recovery.authority, f.recovery.journal, f.recovery.deltas
            ),
        )
        .unwrap();
    }
    config
}

fn journal(f: &Fixture) -> Journal {
    serde_json::from_slice(&std::fs::read(f.recovery.journal.join("journal.json")).unwrap())
        .unwrap()
}

fn witness_files(f: &Fixture) -> (Vec<u8>, Vec<u8>, usize) {
    let records = std::fs::read_dir(f.recovery.deltas.join("records"))
        .map(|entries| entries.count())
        .unwrap_or(0);
    (
        std::fs::read(f.recovery.authority.join("authority.json")).unwrap(),
        std::fs::read(f.recovery.journal.join("journal.json")).unwrap(),
        records,
    )
}

type Grants = (Vec<(String, Vec<u8>)>, Vec<Vec<u8>>, Option<Vec<u8>>);
type ReceiptTamper = dyn Fn(&mut MigrationReceipt, &mut String);

/// Paired devices, invitations and the hub secret, which a restore would wipe.
fn grants(f: &Fixture) -> Grants {
    let conn = Connection::open(&f.database).unwrap();
    let devices = conn
        .prepare("SELECT device_id, bearer_hash FROM devices ORDER BY device_id")
        .unwrap()
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    let invitations = conn
        .prepare("SELECT code_hash FROM invitations ORDER BY code_hash")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    let secret = conn
        .query_row("SELECT secret FROM hub_secret", [], |row| row.get(0))
        .optional()
        .unwrap();
    (devices, invitations, secret)
}

#[tokio::test(flavor = "multi_thread")]
async fn a_managed_hub_migrated_in_place_keeps_identity_generation_and_pairing() {
    let f = fixture();
    let first = app(&f);
    let auth = client(&first, &f).await;
    for (operation, payload) in [("input-first", FIRST), ("input-second", SECOND)] {
        let (status, body) = ingest(&first, &auth, operation, payload).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    let (status, before) = send(&first, "GET", "/v1/history/status", &auth, "").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(before["revision"], 2);
    drop(first);

    // The previous release's database, with a witnessed backup taken on it.
    model_previous_schema(&f.database);
    let grants_before = grants(&f);
    assert!(!grants_before.0.is_empty());
    let digest_before = logical_digest(&Connection::open(&f.database).unwrap()).unwrap();
    let packages = f.dir.join("packages");
    private_dir(&packages);
    cli(
        &f,
        &["snapshot", packages.to_str().unwrap(), "before-upgrade"],
    )
    .unwrap();
    // This build holds the old schema rather than serving or migrating it.
    let held = app(&f);
    let (status, _) = send(&held, "GET", "/v1/history/status", &auth, "").await;
    assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
    assert!(
        gate(&f)
            .open_check()
            .unwrap_err()
            .contains("trackex-hub migrate")
    );
    drop(held);

    migrate(&f).unwrap();
    assert_eq!(user_version(&f), migrations::LATEST);
    assert_eq!(states(&f), ["C", "P", "C", "P", "C", "P", "C"]);
    let chain = journal(&f);
    let upgrade = chain.records.last().unwrap();
    assert_eq!(
        upgrade.migration_receipt,
        Some(MigrationReceipt {
            from: PREVIOUS,
            to: migrations::LATEST,
            transforms: vec![],
        })
    );
    assert_eq!(upgrade.digest, digest_before);
    assert_eq!(upgrade.revision, 3);
    assert_eq!(
        grants(&f),
        grants_before,
        "pairings, invitations and secret kept"
    );

    // Serving again: same identity and generation, the existing bearer works, history intact.
    assert_eq!(gate(&f).settle_interrupted().unwrap(), None);
    gate(&f).open_check().unwrap();
    let served = app(&f);
    let (status, after) = send(&served, "GET", "/v1/history/status", &auth, "").await;
    assert_eq!(status, StatusCode::OK, "{after}");
    assert_eq!(after["identity"], before["identity"]);
    assert_eq!(after["generation"], before["generation"]);
    assert_eq!(after["revision"], 3);
    assert_eq!(point_times(&f), vec![NOW, NOW + 3_600_000]);
    let receipt = send(&served, "GET", "/v1/history/inputs/input-second", &auth, "").await;
    assert_eq!(receipt.0, StatusCode::OK);
    assert_eq!(receipt.1["revision"], 2);
    let later = SECOND.replace("12:00:00Z", "13:00:00Z");
    let (status, body) = ingest(&served, &auth, "input-after-upgrade", &later).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["applied_revision"], 4);
    drop(served);

    // A second run has nothing to do and changes nothing.
    let unchanged = witness_files(&f);
    migrate(&f).unwrap();
    assert_eq!(witness_files(&f), unchanged);

    // The pre-upgrade package still stages across the witnessed upgrade revision.
    let stages = f.dir.join("stages");
    private_dir(&stages);
    let package = packages.join("before-upgrade");
    cli(
        &f,
        &[
            "stage",
            package.to_str().unwrap(),
            stages.to_str().unwrap(),
            "replayed",
        ],
    )
    .unwrap();
    let staged = Connection::open(stages.join("replayed/staged.sqlite")).unwrap();
    assert_eq!(migrations::version(&staged).unwrap(), migrations::LATEST);
    assert_eq!(
        logical_digest(&staged).unwrap(),
        journal(&f).records.last().unwrap().digest
    );
}

/// One interrupted managed migration at `step`, recovered through the existing paths, ending with
/// the hub serving the same identity and generation to the existing bearer.
async fn interrupted_migration(index: usize, step: Step, mode: Mode) {
    let f = fixture();
    let first = app(&f);
    let auth = client(&first, &f).await;
    let (status, before) = ingest(&first, &auth, "input-first", FIRST).await;
    assert_eq!(status, StatusCode::OK, "{before}");
    let (_, status_before) = send(&first, "GET", "/v1/history/status", &auth, "").await;
    drop(first);
    model_previous_schema(&f.database);
    let grants_before = grants(&f);
    let committed = commits(step);

    fault::arm(&f.database, step, mode);
    let outcome = migrate(&f);
    match mode {
        Mode::Fail if committed => {
            // The writer settled its own commit in process.
            outcome.unwrap();
            assert_eq!(states(&f), ["C", "P", "C", "P", "C"]);
        }
        Mode::Fail => {
            // Settled by abort in process: the old schema and revision, nothing pending.
            assert!(outcome.is_err(), "{step:?}");
            assert_eq!(user_version(&f), PREVIOUS, "{step:?}");
            assert_eq!(states(&f), ["C", "P", "C", "P", "A"]);
            let mut conn = Connection::open(&f.database).unwrap();
            let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
            assert_eq!(witness.read(&mut conn).unwrap().revision, 1);
            drop(witness);
            migrate(&f).unwrap();
            assert_eq!(states(&f), ["C", "P", "C", "P", "A", "P", "C"]);
        }
        Mode::Crash => {
            assert!(outcome.is_err(), "{step:?}");
            let expected = if committed {
                migrations::LATEST
            } else {
                PREVIOUS
            };
            assert_eq!(user_version(&f), expected, "{step:?}");
            if committed {
                if index.is_multiple_of(2) {
                    // Service start settles the committed upgrade.
                    match gate(&f).settle_interrupted().unwrap() {
                        Some(Settlement::Committed(head)) => assert_eq!(head.revision, 2),
                        other => panic!("{step:?}: {other:?}"),
                    }
                } else {
                    cli(&f, &["settle"]).unwrap();
                }
                // Rerunning migrate afterwards has nothing left to do.
                migrate(&f).unwrap();
                assert_eq!(states(&f), ["C", "P", "C", "P", "C"]);
            } else {
                // Service start cannot settle on the old schema and stays held.
                assert!(gate(&f).settle_interrupted().is_err());
                assert!(gate(&f).open_check().is_err());
                if index.is_multiple_of(2) {
                    cli(&f, &["abort-prepare"]).unwrap();
                    assert_eq!(states(&f), ["C", "P", "C", "P", "A"]);
                }
                // Rerunning migrate aborts any prepare and upgrades again.
                migrate(&f).unwrap();
                assert_eq!(states(&f), ["C", "P", "C", "P", "A", "P", "C"]);
            }
        }
    }

    assert_eq!(user_version(&f), migrations::LATEST, "{step:?} {mode:?}");
    assert_eq!(grants(&f), grants_before, "{step:?} {mode:?}");
    let chain = journal(&f);
    assert!(chain.records.last().unwrap().migration_receipt.is_some());
    assert_eq!(gate(&f).settle_interrupted().unwrap(), None);
    let app = app(&f);
    let (status, after) = send(&app, "GET", "/v1/history/status", &auth, "").await;
    assert_eq!(status, StatusCode::OK, "{step:?} {mode:?}: {after}");
    assert_eq!(after["identity"], status_before["identity"]);
    assert_eq!(after["generation"], status_before["generation"]);
    assert_eq!(after["revision"], 2);
    let (status, body) = ingest(&app, &auth, "input-second", SECOND).await;
    assert_eq!(status, StatusCode::OK, "{step:?} {mode:?}: {body}");
    assert_eq!(body["applied_revision"], 3);
    assert_eq!(point_times(&f), vec![NOW, NOW + 3_600_000]);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_crash_at_each_migration_step_is_settled_or_aborted_and_serves_again() {
    for (index, step) in STEPS.into_iter().enumerate() {
        interrupted_migration(index, step, Mode::Crash).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_failure_at_each_migration_step_is_settled_in_process() {
    for (index, step) in STEPS.into_iter().enumerate() {
        interrupted_migration(index, step, Mode::Fail).await;
    }
}

/// A test migration after the released ones that rewrites a digested column.
const REWRITE: &str = "UPDATE points SET speed = 7.25";

fn expect_rewrite(conn: &Connection) -> rusqlite::Result<String> {
    conn.execute_batch("SAVEPOINT expect_rewrite;")?;
    conn.execute_batch(REWRITE)?;
    let digest = logical_digest(conn);
    conn.execute_batch("ROLLBACK TO expect_rewrite; RELEASE expect_rewrite;")?;
    digest
}

fn steps_with(rule: DigestRule) -> Vec<migrations::Step> {
    let mut steps = migrations::steps();
    steps.push(migrations::Step {
        sql: REWRITE,
        digest: rule,
    });
    steps
}

async fn previous_hub_with_history() -> Fixture {
    let f = fixture();
    let app = app(&f);
    let auth = client(&app, &f).await;
    let (status, body) = ingest(&app, &auth, "input-first", FIRST).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    drop(app);
    model_previous_schema(&f.database);
    f
}

#[tokio::test(flavor = "multi_thread")]
async fn an_unexpected_digest_change_aborts_and_leaves_the_old_schema_serving() {
    let f = previous_hub_with_history().await;
    let files = witness_files(&f);
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    let error = witness
        .migrate_with(&mut conn, &steps_with(DigestRule::Unchanged))
        .unwrap_err();
    assert!(error.0.contains("declared digest rule"), "{error}");
    // The whole upgrade rolled back, including the released migration before it, and nothing
    // was published: the old schema and its witnessed revision still prove.
    assert_eq!(user_version(&f), PREVIOUS);
    assert_eq!(witness_files(&f), files);
    assert_eq!(witness.read(&mut conn).unwrap().revision, 1);
    let speeds: Vec<f64> = conn
        .prepare("SELECT speed FROM points")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    assert!(speeds.iter().all(|speed| *speed != 7.25));
    drop((witness, conn));

    // The released upgrade still goes through and the hub serves the same history.
    migrate(&f).unwrap();
    assert_eq!(states(&f), ["C", "P", "C", "P", "C"]);
    gate(&f).open_check().unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_declared_digest_transform_is_witnessed_and_bound_by_the_chain() {
    let f = previous_hub_with_history().await;
    let before = journal(&f).records.last().unwrap().digest.clone();
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    let head = witness
        .migrate_with(
            &mut conn,
            &steps_with(DigestRule::Transform(expect_rewrite)),
        )
        .unwrap()
        .unwrap();
    assert_eq!(head.revision, 2);
    let chain = journal(&f);
    let upgrade = chain.records.last().unwrap().clone();
    assert_ne!(upgrade.digest, before);
    assert_eq!(
        upgrade.migration_receipt,
        Some(MigrationReceipt {
            from: PREVIOUS,
            to: migrations::LATEST + 1,
            transforms: vec![migrations::LATEST + 1],
        })
    );
    assert_eq!(witness.read(&mut conn).unwrap(), head);

    // The chain refuses an upgrade record that changes the digest without declaring it, an empty
    // or inverted range, a transform outside the range, and a gap after the previous upgrade.
    let tamper = |edit: &dyn Fn(&mut MigrationReceipt, &mut String)| {
        let mut forged = chain.clone();
        let n = forged.records.len();
        let mut receipt = forged.records[n - 1].migration_receipt.clone().unwrap();
        let mut digest = forged.records[n - 1].digest.clone();
        edit(&mut receipt, &mut digest);
        for record in &mut forged.records[n - 2..] {
            record.migration_receipt = Some(receipt.clone());
            record.digest = digest.clone();
        }
        let prepare_hash = record_hash(&forged.records[n - 2]);
        forged.records[n - 1].predecessor = Some(prepare_hash);
        let hash = record_hash(&forged.records[n - 1]);
        let forged_head = TrustedHead {
            committed_hash: hash.clone(),
            journal_tip: hash,
            ..head.clone()
        };
        super::verify_journal(
            Some(&forged_head),
            Some(&serde_json::to_vec(&forged).unwrap()),
        )
    };
    assert!(tamper(&|_, _| {}).is_ok(), "the rechained control verifies");
    let cases: [&ReceiptTamper; 4] = [
        &|r, _| r.transforms.clear(),
        &|r, _| r.to = r.from,
        &|r, _| r.transforms = vec![r.from],
        &|r, _| r.transforms = vec![r.to, r.to],
    ];
    for (index, case) in cases.iter().enumerate() {
        assert_eq!(
            tamper(case).unwrap_err(),
            Held::InvalidChain,
            "case {index}"
        );
    }

    // A second upgrade must start where the witnessed one ended.
    let mut extended = chain.clone();
    let last = extended.records.last().unwrap().clone();
    let mut prepare = last.clone();
    prepare.state = super::RecordState::Prepared;
    prepare.revision += 1;
    prepare.predecessor = Some(record_hash(&last));
    prepare.migration_receipt = Some(MigrationReceipt {
        from: migrations::LATEST,
        to: migrations::LATEST + 2,
        transforms: vec![],
    });
    let mut commit = prepare.clone();
    commit.state = super::RecordState::Committed;
    commit.predecessor = Some(record_hash(&prepare));
    extended.records.extend([prepare, commit.clone()]);
    let hash = record_hash(&commit);
    let extended_head = TrustedHead {
        revision: commit.revision,
        committed_hash: hash.clone(),
        journal_tip: hash,
        ..head.clone()
    };
    assert_eq!(
        super::verify_journal(
            Some(&extended_head),
            Some(&serde_json::to_vec(&extended).unwrap())
        )
        .unwrap_err(),
        Held::InvalidChain
    );
}

/// A restore migrates its staged copy without a receipt, so the chain's last witnessed
/// upgrade can end below the schema the next upgrade starts from. That upgrade must still prove.
#[test]
fn an_upgrade_after_a_restore_that_crossed_a_schema_version_still_proves() {
    let step = |sql| migrations::Step {
        sql,
        digest: DigestRule::Unchanged,
    };
    let f = fixture();
    model_previous_schema(&f.database);
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    // An earlier witnessed upgrade that ended at the previous schema (its SQL is already applied).
    let mut earlier = migrations::steps();
    earlier.truncate(PREVIOUS as usize - 1);
    earlier.push(step(""));
    conn.pragma_update(None, "user_version", PREVIOUS - 1)
        .unwrap();
    witness
        .migrate_with(&mut conn, &earlier)
        .unwrap()
        .expect("the earlier upgrade is pending");

    // Without a restore in between, an upgrade that does not start where the last one ended is
    // refused before anything is published, and the history still proves.
    let files = witness_files(&f);
    conn.pragma_update(None, "user_version", PREVIOUS - 1)
        .unwrap();
    let error = witness.migrate_with(&mut conn, &earlier).unwrap_err();
    assert!(error.0.contains("does not accept"), "{error}");
    assert_eq!(witness_files(&f), files);
    conn.pragma_update(None, "user_version", PREVIOUS).unwrap();
    assert_eq!(witness.read(&mut conn).unwrap().revision, 1);
    drop((witness, conn));

    // The owner restores with this build instead of migrating.
    let packages = f.dir.join("packages");
    let stages = f.dir.join("stages");
    private_dir(&packages);
    private_dir(&stages);
    let package = packages.join("base");
    cli(&f, &["snapshot", packages.to_str().unwrap(), "base"]).unwrap();
    cli(
        &f,
        &[
            "stage",
            package.to_str().unwrap(),
            stages.to_str().unwrap(),
            "restored",
        ],
    )
    .unwrap();
    let staged = stages.join("restored/staged.sqlite");
    cli(&f, &["activate", staged.to_str().unwrap()]).unwrap();
    assert_eq!(user_version(&f), migrations::LATEST);

    // The next release adds a migration.
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
        .unwrap()
        .with_records(&f.recovery.deltas)
        .unwrap();
    let mut next = migrations::steps();
    next.push(step(""));
    let head = witness.migrate_with(&mut conn, &next).unwrap().unwrap();
    assert_eq!((head.generation, head.revision), (1, 3));
    assert_eq!(
        journal(&f).records.last().unwrap().migration_receipt,
        Some(MigrationReceipt {
            from: migrations::LATEST,
            to: migrations::LATEST + 1,
            transforms: vec![],
        })
    );
    assert_eq!(witness.read(&mut conn).unwrap(), head);
}
