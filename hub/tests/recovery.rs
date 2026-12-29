use hub::recovery::*;
use hub::store::migrations;
use rusqlite::{Connection, types::Value};
use std::sync::atomic::{AtomicUsize, Ordering};

static NEXT: AtomicUsize = AtomicUsize::new(0);
struct Fixture {
    dir: std::path::PathBuf,
    db: Connection,
    journal: Journal,
    head: TrustedHead,
}
impl Fixture {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!(
            "trackex-recovery-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&dir).unwrap();
        let mut db = Connection::open(dir.join("synthetic.sqlite")).unwrap();
        migrations::migrate(&mut db).unwrap();
        db.execute("INSERT INTO points (device_id,ts_ms,utc_offset_min,day,lat,lon,altitude,horizontal_accuracy,speed,course,source,event,synthetic,break_before,keep,import_run) VALUES ('install-a',1,0,'2026-01-01',1.0,2.0,NULL,1.0,0.0,0.0,'phone',NULL,0,0,0,NULL)", []).unwrap();
        let digest = logical_digest(&db).unwrap();
        db.execute(
            "INSERT INTO recovery_state VALUES (1,'history',1,0,?1)",
            [&digest],
        )
        .unwrap();
        let record = Record {
            identity: "history".into(),
            generation: 1,
            revision: 0,
            predecessor: None,
            digest,
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        };
        let head = TrustedHead {
            identity: "history".into(),
            generation: 1,
            revision: 0,
            committed_hash: record_hash(&record),
            journal_tip: record_hash(&record),
        };
        Self {
            dir,
            db,
            journal: Journal {
                version: 1,
                records: vec![record],
            },
            head,
        }
    }
    fn check(&mut self) -> Result<TrustedHead, Held> {
        let bytes = serde_json::to_vec(&self.journal).unwrap();
        admit(&mut self.db, Some(&self.head), Some(&bytes))
    }
    fn prepare(&mut self) {
        let record = Record {
            identity: "history".into(),
            generation: 1,
            revision: self.head.revision + 1,
            predecessor: Some(self.head.committed_hash.clone()),
            digest: logical_digest(&self.db).unwrap(),
            state: RecordState::Prepared,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        };
        self.head.journal_tip = record_hash(&record);
        self.journal.records.push(record);
    }
    fn settle(&mut self) {
        let prepare = self.journal.records.last().unwrap();
        let record = Record {
            identity: prepare.identity.clone(),
            generation: prepare.generation,
            revision: prepare.revision,
            predecessor: Some(record_hash(prepare)),
            digest: prepare.digest.clone(),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        };
        self.head.revision = record.revision;
        self.head.committed_hash = record_hash(&record);
        self.head.journal_tip.clone_from(&self.head.committed_hash);
        self.journal.records.push(record);
    }
    fn append(&mut self) {
        self.prepare();
        self.settle();
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[test]
fn exact_binding_and_missing_authority() {
    let mut f = Fixture::new();
    assert_eq!(f.check(), Ok(f.head.clone()));
    assert_eq!(admit(&mut f.db, None, None), Err(Held::MissingTrustedHead));
    assert_eq!(
        admit(&mut f.db, Some(&f.head), None),
        Err(Held::MissingJournal)
    );
    assert_eq!(
        admit(&mut f.db, Some(&f.head), Some(b"{")),
        Err(Held::MalformedJournal)
    );
    f.db.execute("DELETE FROM recovery_state", []).unwrap();
    assert_eq!(f.check(), Err(Held::MissingMarker));
}

#[test]
fn stale_head_and_recovered_old_marker_are_held() {
    let mut f = Fixture::new();
    let old = f.head.clone();
    let old_journal = serde_json::to_vec(&f.journal).unwrap();
    f.append();
    assert_eq!(
        admit(&mut f.db, Some(&f.head), Some(&old_journal)),
        Err(Held::HeadMismatch)
    );
    let bytes = serde_json::to_vec(&f.journal).unwrap();
    assert_eq!(
        admit(&mut f.db, Some(&old), Some(&bytes)),
        Err(Held::HeadMismatch)
    );
    assert_eq!(f.check(), Err(Held::MarkerMismatch));
    // A matching transport certificate cannot change this result: it is not an input.
}

#[test]
fn missing_middle_fork_and_prepared_tail_are_held() {
    let mut f = Fixture::new();
    f.append();
    f.append();
    let middle = f.journal.records.remove(1);
    assert_eq!(f.check(), Err(Held::InvalidChain));
    f.journal.records.insert(1, middle);
    f.journal.records[1].predecessor = Some("0".repeat(64));
    assert_eq!(f.check(), Err(Held::InvalidChain));
    let mut f = Fixture::new();
    let committed_head = f.head.clone();
    f.prepare();
    let full_journal = serde_json::to_vec(&f.journal).unwrap();
    assert_eq!(
        admit(&mut f.db, Some(&committed_head), Some(&full_journal)),
        Err(Held::UnresolvedTail)
    );
}

#[test]
fn independently_attested_prepare_holds_even_if_the_journal_copy_omits_it() {
    let mut f = Fixture::new();
    let old_journal = serde_json::to_vec(&f.journal).unwrap();
    f.prepare();
    assert_eq!(
        admit(&mut f.db, Some(&f.head), Some(&old_journal)),
        Err(Held::UnresolvedTail)
    );
}

#[test]
fn unchanged_marker_cannot_hide_history_changes() {
    for mutation in [
        "UPDATE points SET lat=3.0",
        "UPDATE points SET import_run='run-1'",
        "UPDATE points SET break_before=1",
        "UPDATE points SET keep=1",
        "INSERT INTO deleted_keys VALUES ('install-a',2,'phone')",
    ] {
        let mut f = Fixture::new();
        f.db.execute(mutation, []).unwrap();
        assert_eq!(f.check(), Err(Held::StateMismatch), "{mutation}");
    }
}

#[test]
fn copied_old_database_is_held_against_current_authority() {
    let mut f = Fixture::new();
    let old_path = f.dir.join("old-copy.sqlite");
    std::fs::copy(f.dir.join("synthetic.sqlite"), &old_path).unwrap();
    f.db.execute(
        "DELETE FROM points WHERE device_id='install-a' AND ts_ms=1 AND source='phone'",
        [],
    )
    .unwrap();
    f.db.execute(
        "INSERT INTO deleted_keys VALUES ('install-a',1,'phone')",
        [],
    )
    .unwrap();
    f.db.execute("INSERT INTO points (device_id,ts_ms,utc_offset_min,day,lat,lon,horizontal_accuracy,speed,course,source,synthetic,break_before,keep) VALUES ('install-b',2,0,'2026-01-01',3.0,4.0,1.0,0.0,0.0,'watch',0,0,0)", []).unwrap();
    f.append();
    let digest = logical_digest(&f.db).unwrap();
    f.db.execute("UPDATE recovery_state SET revision=1, digest=?1", [&digest])
        .unwrap();
    assert_eq!(f.check(), Ok(f.head.clone()));
    let mut old = Connection::open(old_path).unwrap();
    let bytes = serde_json::to_vec(&f.journal).unwrap();
    assert_eq!(
        admit(&mut old, Some(&f.head), Some(&bytes)),
        Err(Held::MarkerMismatch)
    );
}

#[test]
fn matching_prepare_and_commit_admit_but_mismatch_cannot_settle() {
    let mut f = Fixture::new();
    f.prepare();
    assert_eq!(f.check(), Err(Held::UnresolvedTail));
    f.settle();
    f.db.execute("UPDATE recovery_state SET revision=1", [])
        .unwrap();
    assert_eq!(f.check(), Ok(f.head.clone()));
    f.journal.records[2].digest = "0".repeat(64);
    assert_eq!(f.check(), Err(Held::InvalidChain));
    f.journal.records.remove(1);
    assert_eq!(f.check(), Err(Held::InvalidChain));
}

/// Every stored column of every point, typed, in key order.
fn stored_points(db: &Connection) -> Vec<Vec<Value>> {
    let mut statement = db
        .prepare("SELECT * FROM points ORDER BY device_id, ts_ms, source")
        .unwrap();
    let columns = statement.column_count();
    statement
        .query_map([], |row| {
            (0..columns).map(|i| row.get::<_, Value>(i)).collect()
        })
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

#[test]
fn legacy_rows_survive_migration_without_enrolment() {
    let mut db = Connection::open_in_memory().unwrap();
    migrations::migrate_to(&mut db, 10).unwrap();
    // Two synthetic rows with opposite flags. Each day is the local date of its time and offset.
    db.execute_batch(
        "INSERT INTO points (device_id,ts_ms,utc_offset_min,day,lat,lon,altitude,horizontal_accuracy,speed,course,source,event,synthetic,break_before,keep,import_run)
         VALUES ('legacy',1,0,'1970-01-01',1.0,2.0,NULL,1.0,0.0,0.0,'phone',NULL,0,0,0,NULL),
                ('import',86399000,60,'1970-01-02',3.0,4.0,5.0,6.0,7.0,8.0,'gpx','arrived',1,1,1,'run-1');",
    )
    .unwrap();
    let before = stored_points(&db);
    assert_eq!(before.len(), 2);
    migrations::migrate(&mut db).unwrap();
    assert_eq!(migrations::version(&db).unwrap(), migrations::LATEST);
    assert_eq!(stored_points(&db), before);
    assert_eq!(
        db.query_row("SELECT count(*) FROM recovery_state", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn watch_privacy_gap_changes_the_digest_but_an_empty_migration_does_not() {
    let mut fixture = Fixture::new();
    let original = logical_digest(&fixture.db).unwrap();
    fixture
        .db
        .execute("INSERT INTO watch_privacy_gap VALUES ('watch-a', 2)", [])
        .unwrap();
    assert_ne!(logical_digest(&fixture.db).unwrap(), original);
    assert_eq!(fixture.check(), Err(Held::StateMismatch));

    fixture
        .db
        .execute_batch("DROP VIEW watch_gap_successor; DROP TABLE watch_privacy_gap;")
        .unwrap();
    assert_eq!(logical_digest(&fixture.db).unwrap(), original);
}
