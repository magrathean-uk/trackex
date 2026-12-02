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
    fs::remove_file(&authority).unwrap();
    assert!(w.read(&mut f.db).is_err());
    fs::write(&authority, b"{").unwrap();
    assert!(w.read(&mut f.db).is_err());
    fs::write(&authority, saved).unwrap();
    fs::remove_file(f.journal.join("journal.json")).unwrap();
    assert!(w.read(&mut f.db).is_err());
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
