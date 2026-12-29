//! What the journal accepts, how it answers a used operation ID, and what a serving proof costs.
//! Synthetic history only.

use std::collections::BTreeMap;
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::Duration;

use rusqlite::Connection;

use super::crash_tests::{SECOND, app, client, fixture, ingest, revision};
use super::witness::fault::{self, Step};
use super::witness::{ProofCache, Witness};
use super::{
    Held, ImportUndoReceipt, InputReceipt, Journal, Record, RecordState, TrustedHead, record_hash,
    records, verify_journal,
};
use crate::api::delete_keys::KeySet;
use crate::store::points::{NewPoint, Source};

fn record(revision: u64, predecessor: Option<&Record>, state: RecordState) -> Record {
    Record {
        identity: "identity-synthetic".into(),
        generation: 0,
        revision,
        predecessor: predecessor.map(record_hash),
        digest: "0".repeat(64),
        state,
        receipt: None,
        deletion_receipt: None,
        input_receipt: None,
        migration_receipt: None,
    }
}

/// Verify a genesis followed by one revision that `carry` gives its receipt.
fn verify_one(carry: impl Fn(&mut Record)) -> Result<Journal, Held> {
    let genesis = record(0, None, RecordState::Committed);
    let mut prepare = record(1, Some(&genesis), RecordState::Prepared);
    carry(&mut prepare);
    let mut commit = record(1, Some(&prepare), RecordState::Committed);
    carry(&mut commit);
    let hash = record_hash(&commit);
    let head = TrustedHead {
        identity: commit.identity.clone(),
        generation: 0,
        revision: 1,
        committed_hash: hash.clone(),
        journal_tip: hash,
    };
    let journal = Journal {
        version: 1,
        records: vec![genesis, prepare, commit],
    };
    verify_journal(Some(&head), Some(&serde_json::to_vec(&journal).unwrap()))
}

/// Released hubs accept batches and undos of 1000 points, so a journal may hold such receipts
/// whatever a later release accepts over HTTP.
#[test]
fn the_journal_accepts_the_largest_receipts_a_release_has_written() {
    let input = |received: usize| {
        verify_one(|record| {
            record.input_receipt = Some(InputReceipt {
                operation_id: "input-1".into(),
                request_digest: "1".repeat(64),
                delta_digest: "2".repeat(64),
                cutoff: 0,
                revision: 1,
                received,
                added: received,
                dropped_deleted: 0,
                breaks: 0,
                submitter: None,
            });
        })
    };
    assert!(input(1000).is_ok());
    assert_eq!(input(1001).unwrap_err(), Held::InvalidChain);
    let undo = |keys: i64| {
        verify_one(|record| {
            record.receipt = Some(ImportUndoReceipt {
                operation_id: "undo-1".into(),
                source: "gpx".into(),
                run: "run-1".into(),
                requested: (0..keys).collect(),
                cutoff: 0,
                revision: 1,
                removed: Vec::new(),
                suppressed: (0..keys).collect(),
                kept: Vec::new(),
                flags: Vec::new(),
            });
        })
    };
    assert!(undo(1000).is_ok());
    assert_eq!(undo(1001).unwrap_err(), Held::InvalidChain);
}

fn point(ts_ms: i64) -> NewPoint {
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

/// An ID that one kind of operation used is refused to every kind, its own included when the
/// request differs, and only the same request gets the stored receipt back.
#[test]
fn an_operation_id_is_refused_to_every_other_request() {
    #[derive(Clone, Copy, Debug)]
    enum Kind {
        Input,
        Deletion,
        Undo,
    }
    let f = fixture();
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn).unwrap();
    // `n` tells two requests of one kind apart.
    let mut run = |kind: Kind, id: &str, n: i64| -> Result<u64, String> {
        match kind {
            Kind::Input => witness
                .accept_input(&mut conn, &f.recovery.deltas, id, &[point(n)])
                .map(|receipt| receipt.revision),
            Kind::Deletion => witness
                .delete_day(&mut conn, id, &format!("2026-06-{:02}", 10 + n))
                .map(|receipt| receipt.revision),
            Kind::Undo => witness
                .import_undo(
                    &mut conn,
                    id,
                    &KeySet {
                        source: Source::Gpx,
                        run: "run-1".into(),
                        ts_ms: vec![n],
                    },
                )
                .map(|receipt| receipt.revision),
        }
        .map_err(|error| error.to_string())
    };
    let kinds = [
        (Kind::Input, "used-by-input"),
        (Kind::Deletion, "used-by-deletion"),
        (Kind::Undo, "used-by-undo"),
    ];
    for (kind, id) in kinds {
        run(kind, id, 1).unwrap();
    }
    for (used_by, id) in kinds {
        for (kind, _) in kinds {
            assert_eq!(
                run(kind, id, 2),
                Err("operation ID reused".to_owned()),
                "{kind:?} with an ID used by {used_by:?}"
            );
        }
    }
    for (index, (kind, id)) in kinds.into_iter().enumerate() {
        assert_eq!(run(kind, id, 1), Ok(index as u64 + 1), "{kind:?} retried");
    }
}

/// A serving process reads the journal and lists the record store once, however many requests and
/// writes of its own follow. A change made by anything else is still seen.
#[test]
fn a_serving_proof_rereads_neither_the_journal_nor_the_store_after_its_own_writes() {
    let f = fixture();
    let cache = Arc::new(ProofCache::default());
    let mut conn = Connection::open(&f.database).unwrap();
    let mut witness = Witness::lock_cached(
        &f.recovery.authority,
        &f.recovery.journal,
        &conn,
        Arc::clone(&cache),
    )
    .unwrap()
    .with_records(&f.recovery.deltas)
    .unwrap();
    witness.backfill_records(&mut conn).unwrap();
    witness.read(&mut conn).unwrap();
    let costs = || (cache.journal_reads(), cache.store_listings());
    let first = costs();
    assert!(first.0 > 0 && first.1 > 0);
    for day in 1..=3 {
        witness
            .delete_day(
                &mut conn,
                &format!("delete-{day}"),
                &format!("2026-06-0{day}"),
            )
            .unwrap();
        assert_eq!(witness.read(&mut conn).unwrap().revision, day);
    }
    assert_eq!(costs(), first);

    // The journal changed in place: read again, and held.
    let path = f.recovery.journal.join("journal.json");
    let bytes = std::fs::read(&path).unwrap();
    std::fs::write(&path, b"{}").unwrap();
    assert!(witness.read(&mut conn).is_err());
    std::fs::write(&path, &bytes).unwrap();
    let head = witness.read(&mut conn).unwrap();
    assert!(costs().0 > first.0);

    // A record of this history that the chain lacks: listed, read and held.
    let mut stray = record(99, None, RecordState::Committed);
    stray.identity = head.identity;
    records::publish(&f.recovery.deltas, &[&stray]).unwrap();
    let error = witness.read(&mut conn).unwrap_err().to_string();
    assert!(error.contains("beyond"), "{error}");
}

/// A phone that hangs up leaves its write running under the locks. The next request waits for it
/// and is served, rather than being told that the history is held.
#[tokio::test(flavor = "multi_thread")]
async fn a_request_after_a_dropped_upload_waits_for_the_write_to_finish() {
    let f = fixture();
    let hub = app(&f);
    let auth = client(&hub, &f).await;
    let paused = fault::pause(&f.database, Step::BeforeSqliteCommit);
    let upload = tokio::spawn({
        let (hub, auth) = (hub.clone(), auth.clone());
        async move { ingest(&hub, &auth, "input-dropped", SECOND).await }
    });
    tokio::task::block_in_place(|| paused.wait());
    upload.abort();
    assert!(upload.await.unwrap_err().is_cancelled());

    let next = tokio::spawn({
        let (hub, auth) = (hub.clone(), auth.clone());
        async move { revision(&hub, &auth).await }
    });
    tokio::time::sleep(Duration::from_millis(200)).await;
    let waited = !next.is_finished();
    tokio::task::block_in_place(|| paused.wait());
    assert_eq!(
        next.await.unwrap(),
        Some(1),
        "held while the write finished"
    );
    assert!(waited, "answered before the write finished");
}

/// A backfill whose stamp renewal failed after the last record landed leaves nothing missing. The
/// retry must still finish the publication, not report success over the old stamp.
#[test]
fn a_retried_backfill_finishes_publication_when_no_record_is_missing() {
    let f = fixture();
    let open = || {
        let conn = Connection::open(&f.database).unwrap();
        let witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
            .unwrap()
            .with_records(&f.recovery.deltas)
            .unwrap();
        (conn, witness)
    };
    let store = f.recovery.deltas.join(records::RECORDS);
    let replicas = || -> BTreeMap<String, Vec<u8>> {
        std::fs::read_dir(&store)
            .unwrap()
            .map(|entry| entry.unwrap())
            .filter(|entry| !entry.file_name().to_string_lossy().starts_with('.'))
            .map(|entry| {
                let name = entry.file_name().into_string().unwrap();
                (name, std::fs::read(entry.path()).unwrap())
            })
            .collect()
    };
    let (mut conn, mut witness) = open();
    witness
        .accept_input(&mut conn, &f.recovery.deltas, "input-1", &[point(1)])
        .unwrap();
    // The fixture predates its record store. Publish revision zero before removing just the tip.
    assert_eq!(witness.backfill_records(&mut conn).unwrap(), 1);
    let published = replicas();
    let old = records::store_stamp(&f.recovery.deltas).unwrap().unwrap();
    let last = witness.read(&mut conn).unwrap().committed_hash;
    std::fs::remove_file(store.join(&last)).unwrap();

    // The renewal fails: a directory stands where the stamp file is renamed to.
    let stamp = store.join(".stamp");
    std::fs::remove_file(&stamp).unwrap();
    std::fs::create_dir(&stamp).unwrap();
    std::fs::write(stamp.join("keep"), b"x").unwrap();
    assert!(witness.backfill_records(&mut conn).is_err());
    assert_eq!(replicas(), published, "the last record landed");
    // With nothing missing, a retry under the same fault must not report success either.
    assert!(witness.backfill_records(&mut conn).is_err());
    drop((witness, conn));

    // The fault clears with the old stamp still in place.
    std::fs::remove_dir_all(&stamp).unwrap();
    std::fs::write(&stamp, &old).unwrap();
    std::fs::set_permissions(&stamp, std::fs::Permissions::from_mode(0o600)).unwrap();
    let (mut conn, witness) = open();
    assert_eq!(witness.backfill_records(&mut conn).unwrap(), 0);
    assert_ne!(
        records::store_stamp(&f.recovery.deltas).unwrap().unwrap(),
        old
    );
    assert_eq!(replicas(), published);
    // The store alone proves the head, with every replica read.
    let (head, journal) = witness.proof(&mut conn).unwrap();
    let (rebuilt, _) = records::chain_to_head(Some(&f.recovery.deltas), None, &[], &head).unwrap();
    records::check_store(&f.recovery.deltas, &head, &rebuilt).unwrap();
    assert_eq!(
        serde_json::to_vec(&rebuilt).unwrap(),
        serde_json::to_vec(&serde_json::from_slice::<Journal>(&journal).unwrap()).unwrap()
    );
}
