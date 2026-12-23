//! Direct checks of the incremental logical digest (FIX-DEC-HUB-M1-R2).

use rusqlite::{Connection, params};

use super::{ChangeCapture, logical_digest, state_accumulator};
use crate::auth::token;
use crate::store::{Store, migrations};

fn point(conn: &Connection, device: &str, ts_ms: i64, lat: f64) {
    conn.execute(
        "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
             horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
         VALUES (?1, ?2, 60, '2026-06-14', ?3, -0.12, NULL, 5.0, 1.5, 90.0, 'phone', NULL, 0, 0, 1)",
        params![device, ts_ms, lat],
    )
    .unwrap();
}

/// Insert, update and delete across every digested table inside one capture, then check the
/// incremental state against a full scan and that the capture leaves no temporary objects.
fn capture_round(conn: &mut Connection) {
    point(conn, "phone-a", 1_000, 51.5);
    point(conn, "phone-a", 2_000, 51.6);
    let tx = conn.transaction().unwrap();
    let mut state = state_accumulator(&tx).unwrap();
    let capture = ChangeCapture::begin(&tx).unwrap();
    point(&tx, "phone-a", 3_000, 51.7);
    point(&tx, "watch-b", 3_000, 51.8);
    tx.execute(
        "UPDATE points SET lat = 51.55, break_before = 1 WHERE ts_ms = 1000",
        [],
    )
    .unwrap();
    tx.execute("DELETE FROM points WHERE ts_ms = 2000", [])
        .unwrap();
    tx.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('phone-a', 2000, 'phone')",
        [],
    )
    .unwrap();
    tx.execute(
        "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('watch-b', 2500)",
        [],
    )
    .unwrap();
    tx.execute(
        "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES ('phone-a', 2000, 2000)",
        [],
    )
    .unwrap();
    capture.finish(&tx, &mut state).unwrap();
    assert_eq!(state.digest(), logical_digest(&tx).unwrap());
    let leftovers: i64 = tx
        .query_row("SELECT count(*) FROM temp.sqlite_schema", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(leftovers, 0, "capture objects remain");
    tx.commit().unwrap();
}

/// Purged runs are digested history, but an empty or absent `purged_run` table digests like the
/// history before migration 15, and a deletion receipt written before runs were carried reads
/// back and hashes byte for byte as before.
#[test]
fn purged_runs_are_digested_and_older_receipts_are_unchanged() {
    let mut conn = Connection::open_in_memory().unwrap();
    migrations::migrate(&mut conn).unwrap();
    point(&conn, "phone-a", 1_000, 51.5);
    let empty = logical_digest(&conn).unwrap();
    let changes = |conn: &Connection| -> i64 {
        conn.query_row("SELECT changes FROM history_changes", [], |row| row.get(0))
            .unwrap()
    };
    let before = changes(&conn);
    conn.execute(
        "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES ('phone-a', 2000, 3000)",
        [],
    )
    .unwrap();
    assert_ne!(logical_digest(&conn).unwrap(), empty);
    assert_eq!(changes(&conn), before + 1);
    conn.execute_batch("DELETE FROM purged_run; DROP TABLE purged_run;")
        .unwrap();
    assert_eq!(logical_digest(&conn).unwrap(), empty);

    let old = r#"{"operation_id":"area-1","request_digest":"00","cutoff":1,"revision":2,"removed":[],"suppressed":[],"flags":[]}"#;
    let receipt: super::DeletionReceipt = serde_json::from_str(old).unwrap();
    assert!(receipt.purged_runs.is_empty());
    assert_eq!(serde_json::to_string(&receipt).unwrap(), old);
}

/// The capture triggers write to `temp.trackex_digest_log` from TEMP triggers on main tables.
/// SQLite accepts the qualified target in a TEMP trigger body; this proves it for the bundled
/// SQLite in the serving (WAL), staging (rollback journal) and in-memory configurations.
#[test]
fn change_capture_triggers_are_accepted_and_track_every_change() {
    let dir = std::env::temp_dir().join(format!("trackex-digest-{}", token::new_uuid()));
    std::fs::create_dir_all(&dir).unwrap();

    let wal = dir.join("wal.sqlite");
    drop(Store::open(&wal).unwrap());
    let mut conn = Connection::open(&wal).unwrap();
    capture_round(&mut conn);

    let rollback = dir.join("rollback.sqlite");
    let mut conn = Connection::open(&rollback).unwrap();
    let mode: String = conn
        .pragma_update_and_check(None, "journal_mode", "DELETE", |row| row.get(0))
        .unwrap();
    assert_eq!(mode, "delete");
    migrations::migrate(&mut conn).unwrap();
    capture_round(&mut conn);

    let mut conn = Connection::open_in_memory().unwrap();
    migrations::migrate(&mut conn).unwrap();
    capture_round(&mut conn);

    let _ = std::fs::remove_dir_all(&dir);
}

mod legacy {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    use std::path::{Path, PathBuf};

    use rusqlite::Connection;
    use serde_json::json;

    use crate::api::recovery_gate::RecoveryGate;
    use crate::auth::token;
    use crate::config::RecoveryConfig;
    use crate::recovery::witness::{LEGACY_AUTHORITY, LEGACY_JOURNAL, Witness};
    use crate::recovery::{
        Journal, Record, RecordState, is_legacy_digest, legacy_v1_digest, logical_digest,
        record_hash,
    };
    use crate::store::migrations;

    struct Fixture {
        dir: PathBuf,
        database: PathBuf,
        recovery: RecoveryConfig,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    fn private_dir(path: &Path) {
        std::fs::create_dir_all(path).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }

    fn write_private(path: &Path, bytes: &[u8]) {
        let _ = std::fs::remove_file(path);
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .unwrap();
        std::io::Write::write_all(&mut file, bytes).unwrap();
    }

    fn record(identity: &str, revision: u64, predecessor: Option<String>, digest: &str) -> Record {
        Record {
            identity: identity.to_owned(),
            generation: 0,
            revision,
            predecessor,
            digest: digest.to_owned(),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        }
    }

    /// A managed history as the pre-v2 release enrolled it: one point, a genesis record bound
    /// with the version 1 digest, and optionally an interrupted ordinary revision whose SQLite
    /// commit never happened.
    fn v1_fixture(pending: bool) -> Fixture {
        v1_fixture_at(migrations::LATEST, pending, |_| {})
    }

    /// [`v1_fixture`] on the first `schema` migrations, with the rows `add` writes before the
    /// history is enrolled.
    fn v1_fixture_at(schema: u32, pending: bool, add: impl FnOnce(&Connection)) -> Fixture {
        let dir = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("trackex-legacy-{}", token::new_uuid()));
        private_dir(&dir);
        let recovery = RecoveryConfig {
            authority: dir.join("authority"),
            journal: dir.join("journal"),
            deltas: dir.join("deltas"),
        };
        for root in [&recovery.authority, &recovery.journal, &recovery.deltas] {
            private_dir(root);
        }
        let database = recovery.journal.join("history.sqlite");
        write_private(&database, b"");
        let mut conn = Connection::open(&database).unwrap();
        let mode: String = conn
            .pragma_update_and_check(None, "journal_mode", "WAL", |row| row.get(0))
            .unwrap();
        assert_eq!(mode, "wal");
        migrations::migrate_to(&mut conn, schema).unwrap();
        super::point(&conn, "phone-a", 1_000, 51.5);
        add(&conn);
        let digest = legacy_v1_digest(&conn).unwrap();
        assert_ne!(digest, logical_digest(&conn).unwrap());
        let identity = token::new_uuid();
        let genesis = record(&identity, 0, None, &digest);
        let genesis_hash = record_hash(&genesis);
        let mut records = vec![genesis];
        let mut tip = genesis_hash.clone();
        let mut prepare = None;
        if pending {
            let mut p = record(&identity, 1, Some(genesis_hash.clone()), &"ab".repeat(32));
            p.state = RecordState::Prepared;
            tip = record_hash(&p);
            records.push(p.clone());
            prepare = Some(p);
        }
        conn.execute(
            "INSERT INTO recovery_state VALUES (1, ?1, 0, 0, ?2)",
            (&identity, &digest),
        )
        .unwrap();
        drop(conn);
        let journal = Journal {
            version: 1,
            records,
        };
        write_private(
            &recovery.journal.join("journal.json"),
            &serde_json::to_vec(&journal).unwrap(),
        );
        let authority = json!({
            "version": 1,
            "head": {
                "identity": identity,
                "generation": 0,
                "revision": 0,
                "committed_hash": genesis_hash,
                "journal_tip": tip,
            },
            "pending": prepare,
            "enrolling": false,
        });
        write_private(
            &recovery.authority.join("authority.json"),
            &serde_json::to_vec(&authority).unwrap(),
        );
        Fixture {
            dir,
            database,
            recovery,
        }
    }

    fn reenrol(f: &Fixture) -> crate::recovery::TrustedHead {
        let mut conn = Connection::open(&f.database).unwrap();
        let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
        witness.reenrol_v1(&mut conn).unwrap()
    }

    /// A version 1 history is refused with the explicit re-enrolment message at open, and the
    /// offline re-enrolment proves it, archives the old chain and serves it under version 2.
    #[test]
    fn a_v1_history_is_refused_at_open_and_reenrolled_offline() {
        let f = v1_fixture(false);
        let gate = RecoveryGate::new(f.database.clone(), f.recovery.clone());
        assert_eq!(gate.settle_interrupted(), Ok(None));
        let error = gate.open_check().unwrap_err();
        assert!(is_legacy_digest(&error), "{error}");

        let old_journal = std::fs::read(f.recovery.journal.join("journal.json")).unwrap();
        let head = reenrol(&f);
        assert_eq!((head.generation, head.revision), (0, 0));
        assert_eq!(
            std::fs::read(f.recovery.journal.join(LEGACY_JOURNAL)).unwrap(),
            old_journal
        );
        assert!(f.recovery.authority.join(LEGACY_AUTHORITY).exists());
        let gate = RecoveryGate::new(f.database.clone(), f.recovery.clone());
        gate.open_check().unwrap();
        let conn = Connection::open(&f.database).unwrap();
        let points: i64 = conn
            .query_row("SELECT count(*) FROM points", [], |row| row.get(0))
            .unwrap();
        assert_eq!(points, 1);

        // A second run finds a version 2 history and changes nothing.
        let mut conn = Connection::open(&f.database).unwrap();
        let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
        assert!(witness.reenrol_v1(&mut conn).is_err());
        drop(witness);
        RecoveryGate::new(f.database.clone(), f.recovery.clone())
            .open_check()
            .unwrap();
    }

    /// On the previous schema a version 1 history is held with a schema message; the managed
    /// `migrate` refuses it as a version 1 history and changes nothing, and after the offline
    /// re-enrolment it upgrades in place under the new identity.
    #[test]
    fn a_v1_history_on_the_previous_schema_is_reenrolled_before_it_migrates() {
        use crate::recovery::migrate_tests::{PREVIOUS, model_previous_schema};
        let f = v1_fixture(false);
        model_previous_schema(&f.database);
        let gate = RecoveryGate::new(f.database.clone(), f.recovery.clone());
        let error = gate.open_check().unwrap_err();
        assert!(error.contains("trackex-hub migrate"), "{error}");
        let authority = std::fs::read(f.recovery.authority.join("authority.json")).unwrap();
        let mut conn = Connection::open(&f.database).unwrap();
        let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
        let error = witness.migrate_schema(&mut conn).unwrap_err();
        assert!(is_legacy_digest(&error.0), "{error}");
        assert_eq!(migrations::version(&conn).unwrap(), PREVIOUS);
        assert_eq!(
            std::fs::read(f.recovery.authority.join("authority.json")).unwrap(),
            authority
        );
        let head = witness.reenrol_v1(&mut conn).unwrap();
        let upgraded = witness.migrate_schema(&mut conn).unwrap().unwrap();
        assert_eq!(upgraded.identity, head.identity);
        assert_eq!((upgraded.generation, upgraded.revision), (0, 1));
        drop(witness);
        RecoveryGate::new(f.database.clone(), f.recovery.clone())
            .open_check()
            .unwrap();
    }

    /// Enrol the history again and upgrade it. Returns the upgrade's receipt after checking that
    /// the chain, the marker and a full scan agree on the result.
    fn reenrol_and_migrate(f: &Fixture) -> crate::recovery::MigrationReceipt {
        let mut conn = Connection::open(&f.database).unwrap();
        let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
        assert!(is_legacy_digest(
            &witness.migrate_schema(&mut conn).unwrap_err().0
        ));
        let head = witness.reenrol_v1(&mut conn).unwrap();
        let upgraded = witness.migrate_schema(&mut conn).unwrap().unwrap();
        assert_eq!(upgraded.identity, head.identity);
        assert_eq!((upgraded.generation, upgraded.revision), (0, 1));
        assert_eq!(migrations::version(&conn).unwrap(), migrations::LATEST);
        drop(witness);
        RecoveryGate::new(f.database.clone(), f.recovery.clone())
            .open_check()
            .unwrap();
        let journal: Journal = serde_json::from_slice(
            &std::fs::read(f.recovery.journal.join("journal.json")).unwrap(),
        )
        .unwrap();
        let last = journal.records.last().unwrap();
        assert_eq!(last.digest, logical_digest(&conn).unwrap());
        last.migration_receipt.clone().unwrap()
    }

    /// The managed upgrade from what hub 1.0.1 shipped: schema 12 and the version 1 digest.
    #[test]
    fn a_history_of_hub_1_0_1_is_reenrolled_and_migrated() {
        const SHIPPED: u32 = 12;
        let f = v1_fixture_at(SHIPPED, false, |conn| {
            conn.execute(
                "INSERT INTO deleted_keys VALUES ('phone-a', 2000, 'phone')",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('watch-b', 2500)",
                [],
            )
            .unwrap();
        });
        let receipt = reenrol_and_migrate(&f);
        assert_eq!((receipt.from, receipt.to), (SHIPPED, migrations::LATEST));
    }

    /// Purged runs exist from migration 15 on, and migration 18 rewrites the ones recorded too
    /// wide. The upgrade must declare that change of the digest and end on it.
    #[test]
    fn a_managed_upgrade_witnesses_the_split_of_wide_purged_runs() {
        let f = v1_fixture_at(17, false, |conn| {
            conn.execute_batch(
                "INSERT INTO deleted_keys VALUES
                     ('phone-a', 10000, 'phone'),
                     ('phone-a', 20000, 'phone'),
                     ('phone-a', 10000000, 'phone');
                 INSERT INTO purged_run VALUES ('phone-a', 10000, 10000000);",
            )
            .unwrap();
        });
        let receipt = reenrol_and_migrate(&f);
        assert_eq!(receipt.from, 17);
        assert!(receipt.transforms.contains(&18), "{receipt:?}");
        let conn = Connection::open(&f.database).unwrap();
        let runs: Vec<(i64, i64)> = conn
            .prepare("SELECT from_ms, to_ms FROM purged_run ORDER BY from_ms")
            .unwrap()
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(runs, [(10_000, 20_000), (10_000_000, 10_000_000)]);
    }

    /// Settling an interrupted version 1 revision names the version 1 digest instead of failing
    /// its proof obscurely, writes nothing, and the re-enrolment takes the state SQLite holds.
    #[test]
    fn settling_an_interrupted_v1_revision_is_refused_explicitly_and_reenrolment_settles_it() {
        let f = v1_fixture(true);
        let authority = std::fs::read(f.recovery.authority.join("authority.json")).unwrap();
        let journal = std::fs::read(f.recovery.journal.join("journal.json")).unwrap();
        let gate = RecoveryGate::new(f.database.clone(), f.recovery.clone());
        let error = gate.settle_interrupted().unwrap_err();
        assert!(is_legacy_digest(&error), "{error}");
        assert_eq!(
            std::fs::read(f.recovery.authority.join("authority.json")).unwrap(),
            authority
        );
        assert_eq!(
            std::fs::read(f.recovery.journal.join("journal.json")).unwrap(),
            journal
        );

        let head = reenrol(&f);
        assert_eq!((head.generation, head.revision), (0, 0));
        RecoveryGate::new(f.database.clone(), f.recovery.clone())
            .open_check()
            .unwrap();
    }

    /// A database that is neither the version 2 nor the version 1 state stays an ordinary hold,
    /// and re-enrolment refuses it.
    #[test]
    fn a_tampered_v1_history_is_not_reenrolled() {
        let f = v1_fixture(false);
        Connection::open(&f.database)
            .unwrap()
            .execute("UPDATE points SET lat = 51.6", [])
            .unwrap();
        let error = RecoveryGate::new(f.database.clone(), f.recovery.clone())
            .open_check()
            .unwrap_err();
        assert!(!is_legacy_digest(&error), "{error}");
        assert!(error.contains("StateMismatch"), "{error}");
        let mut conn = Connection::open(&f.database).unwrap();
        let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
        assert!(witness.reenrol_v1(&mut conn).is_err());
        assert!(!f.recovery.journal.join(LEGACY_JOURNAL).exists());
    }
}
