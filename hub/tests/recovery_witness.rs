#![cfg(unix)]
use hub::recovery::{Journal, Record, RecordState, logical_digest, record_hash, witness::Witness};
use hub::store::migrations;
use rusqlite::Connection;
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};

struct Fixture {
    root: PathBuf,
    authority: PathBuf,
    journal: PathBuf,
    db: Connection,
}
impl Fixture {
    fn new() -> Self {
        Self::with_db("db.sqlite")
    }

    fn with_db(relative_path: &str) -> Self {
        let root =
            std::env::temp_dir().join(format!("trackex-witness-{}", hub::auth::token::new_uuid()));
        fs::create_dir(&root).unwrap();
        let root = fs::canonicalize(root).unwrap();
        let authority = root.join("authority");
        let journal = root.join("journal");
        fs::create_dir(&authority).unwrap();
        fs::create_dir(&journal).unwrap();
        fs::set_permissions(&authority, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&journal, fs::Permissions::from_mode(0o700)).unwrap();
        let db_path = journal.join(relative_path);
        fs::create_dir_all(db_path.parent().unwrap()).unwrap();
        let mut db = Connection::open(db_path).unwrap();
        migrations::migrate(&mut db).unwrap();
        Self {
            root,
            authority,
            journal,
            db,
        }
    }
    fn lock(&self) -> Witness {
        Witness::lock(&self.authority, &self.journal, &self.db).unwrap()
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}
fn write(path: PathBuf, value: &impl serde::Serialize) {
    fs::write(&path, serde_json::to_vec(value).unwrap()).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

fn staged_copy(f: &Fixture) -> PathBuf {
    let staged = f.root.join("staged.sqlite");
    fs::copy(f.journal.join("db.sqlite"), &staged).unwrap();
    fs::set_permissions(&staged, fs::Permissions::from_mode(0o600)).unwrap();
    staged
}

#[test]
fn fresh_enrol_advance_reopen_and_lock() {
    let mut f = Fixture::new();
    let mut w = f.lock();
    assert!(Witness::lock(&f.authority, &f.journal, &f.db).is_err());
    let h = w.enrol_fresh(&mut f.db, true).unwrap();
    assert_eq!(h.revision, 0);
    let h2 = w
        .issue(&mut f.db, |tx| {
            tx.execute(
                "INSERT INTO deleted_keys VALUES ('synthetic',1,'phone')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    assert_eq!(h2.revision, 1);
    assert_eq!(w.read(&mut f.db).unwrap(), h2);
    assert!(w.enrol_fresh(&mut f.db, true).is_err());
    drop(w);
    assert_eq!(f.lock().read(&mut f.db).unwrap(), h2);
}

#[test]
fn restore_activation_reserves_a_new_generation_and_rebuilds_authority() {
    let mut f = Fixture::new();
    let mut witness = f.lock();
    let original = witness.enrol_fresh(&mut f.db, true).unwrap();
    let stale = f.root.join("stale.sqlite");
    fs::copy(f.journal.join("db.sqlite"), &stale).unwrap();
    fs::set_permissions(&stale, fs::Permissions::from_mode(0o600)).unwrap();
    let prior = witness
        .issue(&mut f.db, |tx| {
            tx.execute(
                "INSERT INTO deleted_keys VALUES ('synthetic',7,'phone')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    let staged = staged_copy(&f);

    // Model an old live database with a current independently retained witness.
    let old_db = std::mem::replace(&mut f.db, Connection::open_in_memory().unwrap());
    drop(old_db);
    fs::copy(&stale, f.journal.join("db.sqlite")).unwrap();
    f.db = Connection::open(f.journal.join("db.sqlite")).unwrap();
    let ticket = witness.prepare_activation(&mut f.db, &staged).unwrap();

    let old_db = std::mem::replace(&mut f.db, Connection::open_in_memory().unwrap());
    f.db = witness.publish_activation(old_db, ticket).unwrap();

    let recovered = witness.read(&mut f.db).unwrap();
    assert_eq!(recovered.identity, original.identity);
    assert_eq!(recovered.generation, prior.generation + 1);
    assert_eq!(recovered.revision, prior.revision + 1);
    assert_eq!(
        f.db.query_row("SELECT count(*) FROM deleted_keys", [], |row| row
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        f.db.query_row("SELECT count(*) FROM devices", [], |row| row
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn interrupted_restore_finishes_only_the_reserved_published_image() {
    let mut f = Fixture::new();
    let mut witness = f.lock();
    witness.enrol_fresh(&mut f.db, true).unwrap();
    witness
        .issue(&mut f.db, |tx| {
            tx.execute(
                "INSERT INTO deleted_keys VALUES ('synthetic',9,'watch')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    let staged = staged_copy(&f);
    let _ticket = witness.prepare_activation(&mut f.db, &staged).unwrap();
    let authority: serde_json::Value =
        serde_json::from_slice(&fs::read(f.authority.join("authority.json")).unwrap()).unwrap();
    let candidate_name = authority["activation"]["candidate_name"].as_str().unwrap();
    let candidate = f.journal.join(candidate_name);
    let live = f.journal.join("db.sqlite");

    let old_db = std::mem::replace(&mut f.db, Connection::open_in_memory().unwrap());
    drop(old_db);
    drop(witness);
    fs::rename(candidate, &live).unwrap();

    let mut reopened = Connection::open(&live).unwrap();
    let mut resumed = Witness::lock(&f.authority, &f.journal, &reopened).unwrap();
    assert!(resumed.read(&mut reopened).is_err());
    let recovered_db = resumed.resume_activation(reopened).unwrap();
    f.db = recovered_db;
    let head = resumed.read(&mut f.db).unwrap();
    assert_eq!(head.generation, 1);
    assert_eq!(head.revision, 2);
    assert_eq!(
        f.db.query_row("SELECT count(*) FROM deleted_keys", [], |row| row
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
}

/// An activation killed before its reservation leaves a full copy of the history beside the
/// database. The next activation removes it, and never the copy the authority has reserved.
#[test]
fn an_activation_removes_the_copy_an_earlier_one_abandoned() {
    let mut f = Fixture::new();
    let mut witness = f.lock();
    witness.enrol_fresh(&mut f.db, true).unwrap();
    let staged = staged_copy(&f);
    let abandoned = [
        ".trackex-activation-abandoned.sqlite",
        ".trackex-activation-abandoned.sqlite-journal",
    ]
    .map(|name| f.journal.join(name));
    for copy in &abandoned {
        fs::copy(&staged, copy).unwrap();
    }
    let _ticket = witness.prepare_activation(&mut f.db, &staged).unwrap();
    for copy in &abandoned {
        assert!(!copy.exists(), "{}", copy.display());
    }
    let authority: serde_json::Value =
        serde_json::from_slice(&fs::read(f.authority.join("authority.json")).unwrap()).unwrap();
    let reserved = f
        .journal
        .join(authority["activation"]["candidate_name"].as_str().unwrap());
    assert!(reserved.is_file());

    // A second activation is refused while one is reserved, and leaves its copy alone.
    assert!(witness.prepare_activation(&mut f.db, &staged).is_err());
    assert!(reserved.is_file());
}

/// An authority older than the journal does not name the copy a later reservation needs. The
/// activation it holds must leave that copy, so the current authority can still finish.
#[test]
fn an_activation_held_by_an_older_authority_keeps_the_reserved_copy() {
    let mut f = Fixture::new();
    let mut witness = f.lock();
    witness.enrol_fresh(&mut f.db, true).unwrap();
    let staged = staged_copy(&f);
    let authority = f.authority.join("authority.json");
    let older = fs::read(&authority).unwrap();
    let _ticket = witness.prepare_activation(&mut f.db, &staged).unwrap();
    let current = fs::read(&authority).unwrap();
    let held: serde_json::Value = serde_json::from_slice(&current).unwrap();
    let reserved = f
        .journal
        .join(held["activation"]["candidate_name"].as_str().unwrap());

    fs::write(&authority, older).unwrap();
    let error = witness
        .prepare_activation(&mut f.db, &staged)
        .unwrap_err()
        .to_string();
    assert!(error.contains("recovery journal held"), "{error}");
    assert!(reserved.is_file(), "the reserved copy was removed");

    fs::write(&authority, current).unwrap();
    let old_db = std::mem::replace(&mut f.db, Connection::open_in_memory().unwrap());
    f.db = witness.resume_activation(old_db).unwrap();
    let head = witness.read(&mut f.db).unwrap();
    assert_eq!((head.generation, head.revision), (1, 1));
}

/// A stage inside the journal root is refused even when it is named like an abandoned copy, and
/// the refusal leaves the supplied file in place.
#[test]
fn a_refused_stage_named_like_an_abandoned_copy_is_preserved() {
    let mut f = Fixture::new();
    let mut witness = f.lock();
    witness.enrol_fresh(&mut f.db, true).unwrap();
    let staged = f.journal.join(".trackex-activation-synthetic.sqlite");
    fs::rename(staged_copy(&f), &staged).unwrap();
    let before = fs::read(&staged).unwrap();
    let authority = fs::read(f.authority.join("authority.json")).unwrap();

    let error = witness
        .prepare_activation(&mut f.db, &staged)
        .expect_err("a stage inside the journal root was accepted");
    assert_eq!(
        error.to_string(),
        "staged database must be outside the active journal root"
    );
    assert!(staged.is_file(), "the refused stage was removed");
    assert_eq!(fs::read(&staged).unwrap(), before);
    assert_eq!(
        fs::read(f.authority.join("authority.json")).unwrap(),
        authority
    );
}

/// HUB-06 (review 1209): an activation interrupted after its reservation, with the working
/// journal lost, must resume from the replay record store; and when the predecessor chain cannot
/// be rebuilt, resume must hold before it replaces the active database.
#[test]
fn interrupted_activation_resumes_without_a_working_journal() {
    let mut f = Fixture::new();
    let deltas = f.root.join("deltas");
    fs::create_dir(&deltas).unwrap();
    fs::set_permissions(&deltas, fs::Permissions::from_mode(0o700)).unwrap();
    let mut witness = f.lock().with_records(&deltas).unwrap();
    witness.enrol_fresh(&mut f.db, true).unwrap();
    witness
        .issue(&mut f.db, |tx| {
            tx.execute(
                "INSERT INTO deleted_keys VALUES ('synthetic',11,'phone')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    let staged = staged_copy(&f);
    let _ticket = witness.prepare_activation(&mut f.db, &staged).unwrap();
    let old_db = std::mem::replace(&mut f.db, Connection::open_in_memory().unwrap());
    drop(old_db);
    drop(witness);
    let live = f.journal.join("db.sqlite");
    let journal = f.journal.join("journal.json");
    let saved_journal = fs::read(&journal).unwrap();
    fs::remove_file(&journal).unwrap();

    // First the predecessor chain is unrecoverable too: resume holds and leaves the active
    // database and the reserved candidate alone.
    let records = deltas.join("records");
    let parked = f.root.join("records-parked");
    fs::rename(&records, &parked).unwrap();
    let before = fs::read(&live).unwrap();
    let reopened = Connection::open(&live).unwrap();
    let mut resumed = Witness::lock(&f.authority, &f.journal, &reopened)
        .unwrap()
        .with_records(&deltas)
        .unwrap();
    assert!(resumed.resume_activation(reopened).is_err());
    drop(resumed);
    assert_eq!(
        fs::read(&live).unwrap(),
        before,
        "the active database was replaced"
    );
    assert!(!journal.exists());

    // With the record store back, resume rebuilds the journal and settles the activation.
    fs::rename(&parked, &records).unwrap();
    let reopened = Connection::open(&live).unwrap();
    let mut resumed = Witness::lock(&f.authority, &f.journal, &reopened)
        .unwrap()
        .with_records(&deltas)
        .unwrap();
    f.db = resumed.resume_activation(reopened).unwrap();
    let head = resumed.read(&mut f.db).unwrap();
    assert_eq!(head.generation, 1);
    assert_eq!(head.revision, 2);
    let rebuilt: Journal = serde_json::from_slice(&fs::read(&journal).unwrap()).unwrap();
    let saved: Journal = serde_json::from_slice(&saved_journal).unwrap();
    assert_eq!(rebuilt.records.len(), saved.records.len() + 1);
    for (a, b) in saved.records.iter().zip(&rebuilt.records) {
        assert_eq!(record_hash(a), record_hash(b));
    }
}

#[test]
fn unsafe_enrolment_and_missing_or_bad_proof_hold() {
    let mut f = Fixture::new();
    let mut w = f.lock();
    assert!(w.enrol_fresh(&mut f.db, false).is_err());
    f.db.execute(
        "INSERT INTO deleted_keys VALUES ('synthetic',1,'phone')",
        [],
    )
    .unwrap();
    assert!(w.enrol_fresh(&mut f.db, true).is_err());
    f.db.execute("DELETE FROM deleted_keys", []).unwrap();
    w.enrol_fresh(&mut f.db, true).unwrap();
    let authority = f.authority.join("authority.json");
    let saved = fs::read(&authority).unwrap();
    // Private like the witness's own files, so each hold below is for the proof, not the mode.
    let write_private = |bytes: &[u8]| {
        fs::write(&authority, bytes).unwrap();
        fs::set_permissions(&authority, fs::Permissions::from_mode(0o600)).unwrap();
    };
    fs::remove_file(&authority).unwrap();
    let error = w.read(&mut f.db).unwrap_err().to_string();
    assert!(error.contains("No such file"), "{error}");
    write_private(b"{");
    let error = w.read(&mut f.db).unwrap_err().to_string();
    assert!(error.contains("EOF while parsing"), "{error}");
    write_private(&saved);
    w.read(&mut f.db).unwrap();
    fs::remove_file(f.journal.join("journal.json")).unwrap();
    let error = w.read(&mut f.db).unwrap_err().to_string();
    assert!(error.contains("No such file"), "{error}");
    assert!(w.enrol_fresh(&mut f.db, true).is_err());
}

#[test]
fn pending_requires_prepare_and_exact_committed_state() {
    let mut f = Fixture::with_db("nested/db.sqlite");
    f.db.pragma_update(None, "journal_mode", "WAL").unwrap();
    f.db.pragma_update(None, "synchronous", "FULL").unwrap();
    let mut w = f.lock();
    let old = w.enrol_fresh(&mut f.db, true).unwrap();
    let path = f.journal.join("journal.json");
    let mut journal: Journal = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    f.db.execute(
        "INSERT INTO deleted_keys VALUES ('synthetic',2,'phone')",
        [],
    )
    .unwrap();
    let digest = logical_digest(&f.db).unwrap();
    let p = Record {
        identity: old.identity.clone(),
        generation: old.generation,
        revision: 1,
        predecessor: Some(old.committed_hash.clone()),
        digest: digest.clone(),
        state: RecordState::Prepared,
        receipt: None,
        deletion_receipt: None,
        input_receipt: None,
        migration_receipt: None,
    };
    let mut held = old.clone();
    held.journal_tip = record_hash(&p);
    let authority = f.authority.join("authority.json");
    write(
        authority.clone(),
        &serde_json::json!({"version":1,"head":held,"pending":p,"enrolling":false}),
    );
    assert!(w.read(&mut f.db).is_err());
    assert!(w.resume(&mut f.db).is_err());
    journal.records.push(p.clone());
    write(path.clone(), &journal);
    assert!(w.resume(&mut f.db).is_err()); // predecessor marker alone cannot prove success
    let reader = Connection::open(f.journal.join("nested/db.sqlite")).unwrap();
    let read_tx = reader.unchecked_transaction().unwrap();
    let observed: i64 = read_tx
        .query_row("SELECT revision FROM recovery_state", [], |row| row.get(0))
        .unwrap();
    assert_eq!(observed, 0);
    f.db.execute("UPDATE recovery_state SET revision=1,digest=?1", [&digest])
        .unwrap();
    assert!(f.journal.join("nested/db.sqlite-wal").is_file());
    f.db.busy_timeout(std::time::Duration::ZERO).unwrap();
    let error = w.resume(&mut f.db).unwrap_err();
    assert!(
        error
            .to_string()
            .contains("SQLite WAL checkpoint incomplete")
    );
    assert!(w.read(&mut f.db).is_err());
    drop(read_tx);
    let head = w.resume(&mut f.db).unwrap();
    assert_eq!(head.revision, 1);
    assert_eq!(w.read(&mut f.db).unwrap(), head);
}

#[test]
fn refuses_unsafe_storage_and_orphaned_enrolment() {
    let mut f = Fixture::new();
    assert!(Witness::lock(&f.authority, &f.authority, &f.db).is_err());
    f.db.pragma_update(None, "synchronous", 0).unwrap();
    assert!(Witness::lock(&f.authority, &f.journal, &f.db).is_err());
    f.db.pragma_update(None, "synchronous", 2).unwrap();
    fs::write(f.authority.join(".authority.json-orphan"), b"partial").unwrap();
    let mut w = f.lock();
    assert!(w.enrol_fresh(&mut f.db, true).is_err());
}

#[test]
fn committed_journal_with_held_authority_finishes_only_exact_chain() {
    let mut f = Fixture::new();
    let mut w = f.lock();
    let old = w.enrol_fresh(&mut f.db, true).unwrap();
    let path = f.journal.join("journal.json");
    let mut journal: Journal = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    f.db.execute(
        "INSERT INTO deleted_keys VALUES ('synthetic',3,'phone')",
        [],
    )
    .unwrap();
    let digest = logical_digest(&f.db).unwrap();
    let p = Record {
        identity: old.identity.clone(),
        generation: old.generation,
        revision: 1,
        predecessor: Some(old.committed_hash.clone()),
        digest: digest.clone(),
        state: RecordState::Prepared,
        receipt: None,
        deletion_receipt: None,
        input_receipt: None,
        migration_receipt: None,
    };
    let c = Record {
        identity: p.identity.clone(),
        generation: p.generation,
        revision: p.revision,
        predecessor: Some(record_hash(&p)),
        digest: digest.clone(),
        state: RecordState::Committed,
        receipt: None,
        deletion_receipt: None,
        input_receipt: None,
        migration_receipt: None,
    };
    let mut held = old;
    held.journal_tip = record_hash(&p);
    write(
        f.authority.join("authority.json"),
        &serde_json::json!({"version":1,"head":held,"pending":p,"enrolling":false}),
    );
    f.db.execute("UPDATE recovery_state SET revision=1,digest=?1", [&digest])
        .unwrap();
    journal.records.push(p);
    journal.records.push(c);
    let original = serde_json::to_vec(&journal).unwrap();
    journal.records[0].digest = "0".repeat(64);
    write(path.clone(), &journal);
    assert!(w.resume(&mut f.db).is_err());
    fs::write(&path, original).unwrap();
    assert_eq!(w.resume(&mut f.db).unwrap().revision, 1);
    assert_eq!(w.read(&mut f.db).unwrap().revision, 1);
}

#[test]
fn interrupted_enrolment_is_never_retried() {
    let mut f = Fixture::new();
    let mut w = f.lock();
    let head = w.enrol_fresh(&mut f.db, true).unwrap();
    write(
        f.authority.join("authority.json"),
        &serde_json::json!({"version":1,"head":head,"pending":null,"enrolling":true}),
    );
    assert!(w.read(&mut f.db).is_err());
    let digest = logical_digest(&f.db).unwrap();
    f.db.execute("DELETE FROM recovery_state", []).unwrap();
    assert!(w.resume(&mut f.db).is_err());
    assert!(w.enrol_fresh(&mut f.db, true).is_err());
    f.db.execute(
        "INSERT INTO recovery_state VALUES (1,?1,0,0,?2)",
        (&head.identity, &digest),
    )
    .unwrap();
    assert_eq!(w.resume(&mut f.db).unwrap(), head);
    assert!(w.enrol_fresh(&mut f.db, true).is_err());
}

#[test]
fn witness_rejects_another_database_and_staged_marker_damage() {
    let mut f = Fixture::new();
    let mut w = f.lock();
    let head = w.enrol_fresh(&mut f.db, true).unwrap();
    let mut other = Connection::open(f.journal.join("other.sqlite")).unwrap();
    migrations::migrate(&mut other).unwrap();
    assert!(w.read(&mut other).is_err());
    assert!(w.enrol_fresh(&mut other, true).is_err());
    assert!(w.resume(&mut other).is_err());
    assert!(w.issue(&mut other, |_| Ok(())).is_err());
    assert!(
        w.issue(&mut f.db, |tx| {
            tx.execute("DELETE FROM recovery_state", [])?;
            Ok(())
        })
        .is_err()
    );
    assert_eq!(w.read(&mut f.db).unwrap(), head);
}

#[test]
fn import_undo_receipt_retry_and_interrupted_settlement() {
    use hub::api::delete_keys::KeySet;
    use hub::store::points::{NewPoint, Source, insert_point};
    let mut f = Fixture::new();
    let mut w = f.lock();
    let genesis = w.enrol_fresh(&mut f.db, true).unwrap();
    let out_of_range = KeySet {
        source: Source::Gpx,
        run: "run".into(),
        ts_ms: vec![i64::MIN, i64::MAX],
    };
    assert_eq!(
        w.import_undo(&mut f.db, "invalid-operation", &out_of_range)
            .unwrap_err()
            .to_string(),
        "invalid undo request"
    );
    assert_eq!(w.read(&mut f.db).unwrap(), genesis);
    w.issue(&mut f.db, |tx| {
        for (ts, run) in [(1, Some("run")), (2, Some("other")), (3, None), (4, None)] {
            let p = NewPoint {
                device_id: "import".into(),
                ts_ms: ts,
                utc_offset_min: 0,
                lat: 0.0,
                lon: 0.0,
                altitude: None,
                horizontal_accuracy: 5.0,
                speed: 0.0,
                course: -1.0,
                source: Source::Gpx,
                event: None,
                synthetic: false,
                break_before: false,
                keep: ts == 2,
                import_run: run.map(str::to_owned),
            };
            insert_point(tx, &p).unwrap();
        }
        Ok(())
    })
    .unwrap();
    let request = KeySet {
        source: Source::Gpx,
        run: "run".into(),
        ts_ms: vec![5, 3, 2, 1, 1],
    };
    let receipt = w.import_undo(&mut f.db, "operation-1", &request).unwrap();
    assert_eq!((receipt.cutoff, receipt.revision), (1, 2));
    assert_eq!(receipt.removed, vec![1]);
    assert_eq!(receipt.suppressed, vec![1, 5]);
    assert_eq!(receipt.kept, vec![2, 3]);
    assert_eq!(receipt.flags.len(), 1);
    assert_eq!(receipt.flags[0].ts_ms, 2);
    assert!(receipt.flags[0].old_keep && receipt.flags[0].new_keep);
    let path = f.journal.join("journal.json");
    let bytes = fs::read(&path).unwrap();
    assert_eq!(
        w.import_undo(&mut f.db, "operation-1", &request).unwrap(),
        receipt
    );
    assert_eq!(fs::read(&path).unwrap(), bytes);
    let reordered = KeySet {
        ts_ms: vec![1, 2, 3, 5, 5],
        ..request.clone()
    };
    assert_eq!(
        w.import_undo(&mut f.db, "operation-1", &reordered).unwrap(),
        receipt
    );
    assert_eq!(fs::read(&path).unwrap(), bytes);
    let different = KeySet {
        ts_ms: vec![1],
        ..request.clone()
    };
    assert!(w.import_undo(&mut f.db, "operation-1", &different).is_err());
    // Reconstruct the durable boundary after SQLite commit and prepare publication using the
    // actual records emitted by the production path. The authority remains independently held.
    let mut journal: Journal = serde_json::from_slice(&bytes).unwrap();
    journal.records.pop().unwrap();
    let prepare = journal.records.last().unwrap().clone();
    write(path.clone(), &journal);
    let authority_path = f.authority.join("authority.json");
    let mut authority: serde_json::Value =
        serde_json::from_slice(&fs::read(&authority_path).unwrap()).unwrap();
    let predecessor = &journal.records[journal.records.len() - 2];
    authority["head"]["revision"] = predecessor.revision.into();
    authority["head"]["committed_hash"] = record_hash(predecessor).into();
    authority["head"]["journal_tip"] = record_hash(&prepare).into();
    authority["pending"] = serde_json::to_value(&prepare).unwrap();
    write(authority_path, &authority);
    assert!(w.import_undo(&mut f.db, "other-op", &request).is_err());
    assert_eq!(
        w.import_undo(&mut f.db, "operation-1", &request).unwrap(),
        receipt
    );
    assert_eq!(fs::read(path).unwrap(), bytes);
}

#[test]
fn day_and_area_deletion_receipts_capture_exact_effects_and_retry() {
    use hub::api::delete::Circle;
    use hub::store::points::{NewPoint, Source, insert_point};
    let mut f = Fixture::new();
    let mut w = f.lock();
    w.enrol_fresh(&mut f.db, true).unwrap();
    w.issue(&mut f.db, |tx| {
        for (ts, lon) in [(1, -0.003), (10_001, 0.003)] {
            insert_point(
                tx,
                &NewPoint {
                    device_id: "synthetic".into(),
                    ts_ms: ts,
                    utc_offset_min: 0,
                    lat: 0.0,
                    lon,
                    altitude: None,
                    horizontal_accuracy: 5.0,
                    speed: 0.0,
                    course: -1.0,
                    source: Source::Phone,
                    event: None,
                    synthetic: false,
                    break_before: false,
                    keep: false,
                    import_run: None,
                },
            )
            .unwrap();
        }
        Ok(())
    })
    .unwrap();
    let circle = Circle {
        lat: 0.0,
        lon: 0.0,
        radius_m: 100.0,
    };
    let area = w.delete_area(&mut f.db, "area-1", &circle).unwrap();
    assert!(area.removed.is_empty());
    assert!(area.suppressed.is_empty());
    assert!(area.flags.iter().any(|f| !f.old_break && f.new_break));
    assert_eq!(w.delete_area(&mut f.db, "area-1", &circle).unwrap(), area);
    assert!(w.delete_day(&mut f.db, "area-1", "1970-01-01").is_err());
    // Restore the independently held post-commit boundary and settle the same reservation.
    let path = f.journal.join("journal.json");
    let bytes = fs::read(&path).unwrap();
    let mut journal: Journal = serde_json::from_slice(&bytes).unwrap();
    journal.records.pop().unwrap();
    let prepare = journal.records.last().unwrap().clone();
    write(path.clone(), &journal);
    let authority_path = f.authority.join("authority.json");
    let mut authority: serde_json::Value =
        serde_json::from_slice(&fs::read(&authority_path).unwrap()).unwrap();
    let predecessor = &journal.records[journal.records.len() - 2];
    authority["head"]["revision"] = predecessor.revision.into();
    authority["head"]["committed_hash"] = record_hash(predecessor).into();
    authority["head"]["journal_tip"] = record_hash(&prepare).into();
    authority["pending"] = serde_json::to_value(&prepare).unwrap();
    write(authority_path, &authority);
    assert!(w.delete_day(&mut f.db, "another", "1970-01-01").is_err());
    assert_eq!(w.delete_area(&mut f.db, "area-1", &circle).unwrap(), area);
    assert_eq!(fs::read(path).unwrap(), bytes);
    let day = w.delete_day(&mut f.db, "day-1", "1970-01-01").unwrap();
    assert_eq!(day.removed.len(), 2);
    assert_eq!(day.suppressed, day.removed);
    assert_eq!(w.delete_day(&mut f.db, "day-1", "1970-01-01").unwrap(), day);
    assert!(w.delete_day(&mut f.db, "day-1", "1970-01-02").is_err());
}

#[test]
fn area_receipt_includes_drawn_edge_flags_across_local_days() {
    use hub::api::delete::Circle;
    use hub::store::points::{NewPoint, Source, insert_point};
    let mut f = Fixture::new();
    let mut w = f.lock();
    w.enrol_fresh(&mut f.db, true).unwrap();
    let t0 = 1_781_479_800_000_i64;
    w.issue(&mut f.db, |tx| {
        for (ts, offset, lat, lon) in [
            (t0, 0, 0.0, -0.003),
            (t0 + 10_000, 60, 0.0045, 0.0),
            (t0 + 20_000, 0, 0.0, 0.003),
        ] {
            insert_point(
                tx,
                &NewPoint {
                    device_id: "synthetic".into(),
                    ts_ms: ts,
                    utc_offset_min: offset,
                    lat,
                    lon,
                    altitude: None,
                    horizontal_accuracy: 5.0,
                    speed: 0.0,
                    course: -1.0,
                    source: Source::Phone,
                    event: None,
                    synthetic: false,
                    break_before: false,
                    keep: false,
                    import_run: None,
                },
            )
            .unwrap();
        }
        Ok(())
    })
    .unwrap();
    let receipt = w
        .delete_area(
            &mut f.db,
            "drawn-edge",
            &Circle {
                lat: 0.0,
                lon: 0.0,
                radius_m: 100.0,
            },
        )
        .unwrap();
    assert!(receipt.removed.is_empty());
    assert!(
        receipt
            .flags
            .iter()
            .any(|flag| flag.ts_ms == t0 + 20_000 && !flag.old_break && flag.new_break)
    );
}

#[test]
fn accepted_input_delta_is_linked_private_and_retried() {
    use hub::api::ingest::InputDelta;
    use hub::recovery::verify_journal;
    use hub::store::points::{NewPoint, Source};
    let mut f = Fixture::new();
    let root = f.root.join("backup");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let mut w = f.lock();
    w.enrol_fresh(&mut f.db, true).unwrap();
    w.issue(&mut f.db, |tx| {
        tx.execute(
            "INSERT INTO deleted_keys VALUES ('synthetic',2,'phone')",
            [],
        )?;
        Ok(())
    })
    .unwrap();
    let p = NewPoint {
        device_id: "synthetic".into(),
        ts_ms: 1,
        utc_offset_min: 0,
        lat: 1.0,
        lon: 2.0,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 0.0,
        course: -1.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    };
    let mut broken = p.clone();
    broken.break_before = true;
    let mut deleted = p.clone();
    deleted.ts_ms = 2;
    let batch = vec![p.clone(), broken, p.clone(), deleted];
    let receipt = w.accept_input(&mut f.db, &root, "input-1", &batch).unwrap();
    assert_eq!(
        (
            receipt.cutoff,
            receipt.revision,
            receipt.received,
            receipt.added,
            receipt.dropped_deleted,
            receipt.breaks
        ),
        (1, 2, 4, 1, 1, 1)
    );
    assert_eq!(
        w.accept_input(&mut f.db, &root, "input-1", &batch).unwrap(),
        receipt
    );
    assert!(
        w.accept_input(&mut f.db, &root, "input-1", std::slice::from_ref(&p))
            .is_err()
    );
    let (head, journal) = w.proof(&mut f.db).unwrap();
    // The receipt in the verified journal names the delta file, and the file holds the batch.
    let chain = verify_journal(Some(&head), Some(&journal)).unwrap();
    assert!(chain.records.iter().any(|r| {
        matches!(r.state, RecordState::Committed) && r.input_receipt.as_ref() == Some(&receipt)
    }));
    let artifact = root.join(&receipt.delta_digest);
    let delta: InputDelta = serde_json::from_slice(&fs::read(&artifact).unwrap()).unwrap();
    assert_eq!(delta.points, vec![p]);
    assert_eq!(delta.flags.len(), 1);
    assert!(!delta.flags[0].old_break && delta.flags[0].new_break);
    assert!(
        !String::from_utf8(journal.clone())
            .unwrap()
            .contains("\"lat\"")
    );
    assert_eq!(
        fs::metadata(&artifact).unwrap().permissions().mode() & 0o077,
        0
    );
    // Recreate a held prepare after the SQL commit, then require the exact delta to settle it.
    let journal_path = f.journal.join("journal.json");
    let original_journal = fs::read(&journal_path).unwrap();
    let mut chain: Journal = serde_json::from_slice(&original_journal).unwrap();
    chain.records.pop().unwrap();
    let prepare = chain.records.last().unwrap().clone();
    let predecessor = &chain.records[chain.records.len() - 2];
    let authority_path = f.authority.join("authority.json");
    let mut authority: serde_json::Value =
        serde_json::from_slice(&fs::read(&authority_path).unwrap()).unwrap();
    authority["head"]["revision"] = predecessor.revision.into();
    authority["head"]["committed_hash"] = record_hash(predecessor).into();
    authority["head"]["journal_tip"] = record_hash(&prepare).into();
    authority["pending"] = serde_json::to_value(&prepare).unwrap();
    write(journal_path.clone(), &chain);
    write(authority_path, &authority);
    let artifact_bytes = fs::read(&artifact).unwrap();
    fs::remove_file(&artifact).unwrap();
    assert!(w.resume(&mut f.db).is_err());
    assert!(w.accept_input(&mut f.db, &root, "input-1", &batch).is_err());
    fs::write(&artifact, artifact_bytes).unwrap();
    fs::set_permissions(&artifact, fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        w.accept_input(&mut f.db, &root, "input-1", &batch).unwrap(),
        receipt
    );
    assert_eq!(fs::read(journal_path).unwrap(), original_journal);
    fs::remove_file(artifact).unwrap();
    assert!(w.accept_input(&mut f.db, &root, "input-1", &batch).is_err());
}

/// An enrolled history with one revision whose restore activation was reserved and then
/// interrupted before publication. Returns the deltas root, the active database and the journal.
fn interrupted_activation(f: &mut Fixture) -> (PathBuf, PathBuf, PathBuf) {
    let deltas = f.root.join("deltas");
    fs::create_dir(&deltas).unwrap();
    fs::set_permissions(&deltas, fs::Permissions::from_mode(0o700)).unwrap();
    let mut witness = f.lock().with_records(&deltas).unwrap();
    witness.enrol_fresh(&mut f.db, true).unwrap();
    witness
        .issue(&mut f.db, |tx| {
            tx.execute(
                "INSERT INTO deleted_keys VALUES ('synthetic',11,'phone')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    let staged = staged_copy(f);
    let _ticket = witness.prepare_activation(&mut f.db, &staged).unwrap();
    drop(std::mem::replace(
        &mut f.db,
        Connection::open_in_memory().unwrap(),
    ));
    drop(witness);
    (
        deltas,
        f.journal.join("db.sqlite"),
        f.journal.join("journal.json"),
    )
}

fn resume_leaves_the_database(f: &Fixture, deltas: &std::path::Path, live: &std::path::Path) {
    let before = fs::read(live).unwrap();
    let reopened = Connection::open(live).unwrap();
    let mut resumed = Witness::lock(&f.authority, &f.journal, &reopened)
        .unwrap()
        .with_records(deltas)
        .unwrap();
    assert!(resumed.resume_activation(reopened).is_err());
    drop(resumed);
    assert_eq!(
        fs::read(live).unwrap(),
        before,
        "the active database was replaced"
    );
}

/// HUB-06 (check 1209-3b): a parseable working journal that holds the reserved prepare must have
/// its prefix verified against the reserved predecessor before the active image is replaced.
#[test]
fn resume_verifies_the_journal_prefix_before_replacing_the_database() {
    let mut f = Fixture::new();
    let (deltas, live, journal) = interrupted_activation(&mut f);
    let mut parsed: Journal = serde_json::from_slice(&fs::read(&journal).unwrap()).unwrap();
    let before_prepare = parsed.records.len() - 2;
    let digest = &mut parsed.records[before_prepare].digest;
    *digest = if digest.starts_with('0') {
        "1".repeat(digest.len())
    } else {
        "0".repeat(digest.len())
    };
    write(journal, &parsed);
    resume_leaves_the_database(&f, &deltas, &live);
}

/// HUB-06 (check 1209-3b): with the working journal lost, resume must run the full replay record
/// store check, so surviving history newer than the old reservation holds before the active image
/// is replaced.
#[test]
fn resume_without_a_journal_holds_on_newer_replay_records() {
    let mut f = Fixture::new();
    let (deltas, live, journal) = interrupted_activation(&mut f);
    let parsed: Journal = serde_json::from_slice(&fs::read(&journal).unwrap()).unwrap();
    let mut newer: Record = parsed.records.last().unwrap().clone();
    newer.revision = 99;
    newer.state = RecordState::Committed;
    let name = deltas.join("records").join(record_hash(&newer));
    write(name, &newer);
    fs::remove_file(&journal).unwrap();
    resume_leaves_the_database(&f, &deltas, &live);
}

/// Issue 272: a working journal that extends beyond the reserved prepare with a record that is
/// not its commit must hold before the active image is replaced, not after.
#[test]
fn resume_checks_the_journal_tail_before_replacing_the_database() {
    let mut f = Fixture::new();
    let (deltas, live, journal) = interrupted_activation(&mut f);
    let mut parsed: Journal = serde_json::from_slice(&fs::read(&journal).unwrap()).unwrap();
    let mut beyond: Record = parsed.records.last().unwrap().clone();
    beyond.revision += 1;
    beyond.state = RecordState::Committed;
    parsed.records.push(beyond);
    write(journal, &parsed);
    resume_leaves_the_database(&f, &deltas, &live);
}
