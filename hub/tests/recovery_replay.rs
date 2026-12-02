#![cfg(unix)]
use hub::{
    api::ingest::parse_timestamp,
    backup,
    recovery::{
        self,
        replay::{self, Effects, FlagChange, Key, Removal, Revision},
        witness::Witness,
    },
    store::{
        migrations,
        points::{NewPoint, Source, insert_point},
    },
};
use rusqlite::Connection;
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};
struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn point(ts: i64) -> NewPoint {
    NewPoint {
        device_id: "import".into(),
        ts_ms: ts,
        utc_offset_min: 0,
        lat: 1.,
        lon: 2.,
        altitude: None,
        horizontal_accuracy: 1.,
        speed: 0.,
        course: 0.,
        source: Source::Gpx,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: Some("run-1".into()),
    }
}
fn key(ts: i64) -> Key {
    Key {
        device_id: "import".into(),
        ts_ms: ts,
        source: "gpx".into(),
    }
}
#[test]
fn replay_is_atomic_and_preserves_later_input() {
    let root =
        Temp(std::env::temp_dir().join(format!("trackex-replay-{}", hub::auth::token::new_uuid())));
    fs::create_dir(&root.0).unwrap();
    let root_path = fs::canonicalize(&root.0).unwrap();
    let (authority, journal_dir, out) = (
        root_path.join("authority"),
        root_path.join("journal"),
        root_path.join("out"),
    );
    for dir in [&authority, &journal_dir, &out] {
        fs::create_dir(dir).unwrap();
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut db = Connection::open(journal_dir.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut witness = Witness::lock(&authority, &journal_dir, &db).unwrap();
    witness.enrol_fresh(&mut db, true).unwrap();
    witness
        .issue(&mut db, |tx| {
            insert_point(tx, &point(1)).unwrap();
            insert_point(tx, &point(10)).unwrap();
            Ok(())
        })
        .unwrap();
    let package = backup::recovery::snapshot(&mut db, &witness, &out, "base").unwrap();
    let before = fs::read(package.join("snapshot.sqlite")).unwrap();
    witness
        .issue(&mut db, |tx| {
            tx.execute("DELETE FROM points WHERE ts_ms=1", [])?;
            tx.execute("INSERT INTO deleted_keys VALUES ('import',1,'gpx')", [])?;
            tx.execute(
                "UPDATE points SET break_before=1, keep=1 WHERE ts_ms=10",
                [],
            )?;
            Ok(())
        })
        .unwrap();
    // Valid at the ingest boundary. Its UTC year is earlier than its four-digit local year.
    let (later_timestamp, later_offset) = parse_timestamp("0001-01-01T00:00:00+14:00").unwrap();
    let mut later = point(later_timestamp);
    later.utc_offset_min = later_offset;
    witness
        .issue(&mut db, |tx| {
            insert_point(tx, &later).unwrap();
            Ok(())
        })
        .unwrap();
    let (head, journal) = witness.proof(&mut db).unwrap();
    let journal_before = fs::read(journal_dir.join("journal.json")).unwrap();
    let chain = recovery::verify_journal(Some(&head), Some(&journal)).unwrap();
    let hashes: Vec<_> = chain
        .records
        .iter()
        .filter(|r| matches!(r.state, recovery::RecordState::Committed))
        .map(recovery::record_hash)
        .collect();
    let changes = vec![
        Revision {
            committed_hash: hashes[2].clone(),
            effects: Effects::Deletion {
                removals: vec![Removal::Exact {
                    key: key(1),
                    expected_import_run: Some("run-1".into()),
                }],
                suppress: vec![key(1)],
                flags: vec![FlagChange {
                    key: key(10),
                    old_break: false,
                    old_keep: false,
                    new_break: true,
                    new_keep: true,
                }],
            },
        },
        Revision {
            committed_hash: hashes[3].clone(),
            effects: Effects::Input {
                points: vec![later],
                flags: vec![],
            },
        },
    ];
    assert!(replay::stage(&package, &head, &journal, &changes[..1], &out, "gap").is_err());
    let mut wrong_run = changes.clone();
    if let Effects::Deletion { removals, .. } = &mut wrong_run[0].effects {
        *removals = vec![Removal::ImportRun {
            key: key(1),
            run: "other-run".into(),
        }];
    }
    assert!(replay::stage(&package, &head, &journal, &wrong_run, &out, "wrong-run").is_err());
    let mut revived = changes.clone();
    if let Effects::Input { points, .. } = &mut revived[1].effects {
        *points = vec![point(1)];
    }
    assert!(replay::stage(&package, &head, &journal, &revived, &out, "revived").is_err());
    let mut overflow = changes.clone();
    if let Effects::Input { points, .. } = &mut overflow[1].effects {
        points[0].ts_ms = i64::MAX;
    }
    assert!(replay::stage(&package, &head, &journal, &overflow, &out, "overflow").is_err());
    let mut bad = changes.clone();
    if let Effects::Input { points, .. } = &mut bad[1].effects {
        points[0].ts_ms = 3;
    }
    assert_eq!(
        replay::stage(&package, &head, &journal, &bad, &out, "retry").unwrap_err(),
        "replayed digest mismatch"
    );
    assert!(!out.join("retry").exists());
    let staged = replay::stage(&package, &head, &journal, &changes, &out, "retry").unwrap();
    assert!(replay::stage(&package, &head, &journal, &changes, &out, "retry").is_err());
    let mut copy = Connection::open(staged.join("staged.sqlite")).unwrap();
    recovery::admit(&mut copy, Some(&head), Some(&journal)).unwrap();
    assert_eq!(
        copy.query_row(
            "SELECT day FROM points WHERE ts_ms=?1",
            [later_timestamp],
            |r| { r.get::<_, String>(0) }
        )
        .unwrap(),
        "0001-01-01"
    );
    assert_eq!(
        copy.query_row("SELECT count(*) FROM deleted_keys", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        copy.query_row(
            "SELECT break_before AND keep FROM points WHERE ts_ms=10",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap(),
        true
    );
    assert_eq!(fs::read(package.join("snapshot.sqlite")).unwrap(), before);
    assert_eq!(
        fs::read(journal_dir.join("journal.json")).unwrap(),
        journal_before
    );
}
