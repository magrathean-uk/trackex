//! Offline replay into a new private image. This is not activation or permission to serve.
//! The caller supplies a fresh independent settled head, complete journal and authenticated
//! effects, and must keep the package and private output root stable and exclude other writers.
use super::{
    ChangeCapture, Journal, RecordState, TrustedHead, logical_digest, record_hash,
    verify_binding_state, verify_journal,
};
use crate::{
    backup::recovery::{VerifiedBase, copy_replay_image},
    store::points::{NewPoint, insert_point},
};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use std::{
    fs::{self, File},
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
};

#[derive(Clone, Debug)]
pub struct Key {
    pub device_id: String,
    pub ts_ms: i64,
    pub source: String,
}

/// The anchored predecessor digest binds each row; effects contain no point payload.
#[derive(Clone, Debug)]
pub enum Removal {
    Exact {
        key: Key,
        expected_import_run: Option<String>,
    },
    ImportRun {
        key: Key,
        run: String,
    },
    /// A day/area receipt records the canonical key, bound to the preceding digest.
    Canonical {
        key: Key,
    },
}
#[derive(Clone, Debug)]
pub struct FlagChange {
    pub key: Key,
    pub old_break: bool,
    pub old_keep: bool,
    pub new_break: bool,
    pub new_keep: bool,
}
#[derive(Clone, Debug)]
pub enum Effects {
    Activation,
    /// An in-place schema upgrade that kept the logical history. The staged copy is already at
    /// this build's schema, so it changes no row; its digest is still checked.
    Migration,
    Deletion {
        removals: Vec<Removal>,
        suppress: Vec<Key>,
        flags: Vec<FlagChange>,
        /// The time runs an area purge recorded (issue #270); empty for other deletions.
        purged_runs: Vec<super::PurgedRun>,
    },
    Input {
        points: Vec<NewPoint>,
        flags: Vec<FlagChange>,
        watch_privacy_gaps: Vec<crate::api::ingest::WatchPrivacyGap>,
    },
}
#[derive(Clone, Debug)]
pub struct Revision {
    pub committed_hash: String,
    pub effects: Effects,
}

/// The longest device ID a recorded run may carry. It belongs to the receipt format, so it may be
/// raised but never lowered, whatever the ingest route accepts.
const MAX_RUN_DEVICE_ID: usize = 128;
const _: () = assert!(crate::api::ingest::MAX_DEVICE_ID_LEN <= MAX_RUN_DEVICE_ID);

/// The hidden directory a stage is built in before it gets its name.
const PARTIAL_STAGE: &str = ".replay-";

type Result<T> = std::result::Result<T, String>;
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}
fn key(p: &NewPoint) -> Key {
    Key {
        device_id: p.device_id.clone(),
        ts_ms: p.ts_ms,
        source: p.source.as_str().into(),
    }
}
fn valid_point(p: &NewPoint) -> Result<()> {
    if !(-840..=840).contains(&p.utc_offset_min)
        || p.ts_ms
            .checked_add(i64::from(p.utc_offset_min) * 60_000)
            .is_none()
    {
        return Err("point timestamp or offset out of range".into());
    }
    Ok(())
}
fn flags(tx: &Transaction<'_>, changes: &[FlagChange]) -> Result<()> {
    for f in changes {
        let suppressed: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM deleted_keys WHERE device_id=?1 AND ts_ms=?2 AND source=?3)", params![f.key.device_id,f.key.ts_ms,f.key.source], |r| r.get(0)).map_err(err)?;
        if suppressed {
            return Err("flag key suppressed".into());
        }
        let n = tx.execute("UPDATE points SET break_before=?1, keep=?2 WHERE device_id=?3 AND ts_ms=?4 AND source=?5 AND break_before=?6 AND keep=?7", params![f.new_break, f.new_keep, f.key.device_id, f.key.ts_ms, f.key.source, f.old_break, f.old_keep]).map_err(err)?;
        if n != 1 {
            return Err("flag precondition mismatch".into());
        }
    }
    Ok(())
}
fn apply(tx: &Transaction<'_>, effects: &Effects) -> Result<()> {
    match effects {
        Effects::Activation | Effects::Migration => {}
        Effects::Deletion {
            removals,
            suppress,
            flags: changes,
            purged_runs,
        } => {
            for removal in removals {
                let n = match removal {
                    Removal::ImportRun { key: k, run } => {
                        if !crate::store::points::is_run_token(run)
                            || k.device_id != "import"
                            || !matches!(k.source.as_str(), "health" | "gpx" | "timeline")
                        {
                            return Err("invalid import run boundary".into());
                        }
                        tx.execute("DELETE FROM points WHERE device_id=?1 AND ts_ms=?2 AND source=?3 AND import_run=?4", params![k.device_id, k.ts_ms, k.source, run]).map_err(err)?
                    }
                    Removal::Canonical { key: k } => tx.execute(
                        "DELETE FROM points WHERE device_id=?1 AND ts_ms=?2 AND source=?3",
                        params![k.device_id,k.ts_ms,k.source],
                    ).map_err(err)?,
                    Removal::Exact { key: k, expected_import_run } => tx.execute(
                        "DELETE FROM points WHERE device_id=?1 AND ts_ms=?2 AND source=?3 AND import_run IS ?4",
                        params![k.device_id,k.ts_ms,k.source,expected_import_run],
                    ).map_err(err)?,
                };
                if n != 1 {
                    return Err("removal precondition mismatch".into());
                }
            }
            for k in suppress {
                let present: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM points WHERE device_id=?1 AND ts_ms=?2 AND source=?3)", params![k.device_id,k.ts_ms,k.source], |r| r.get(0)).map_err(err)?;
                if present {
                    return Err("cannot suppress a retained row".into());
                }
                tx.execute(
                    "INSERT INTO deleted_keys VALUES (?1,?2,?3)",
                    params![k.device_id, k.ts_ms, k.source],
                )
                .map_err(err)?;
            }
            flags(tx, changes)?;
            for run in purged_runs {
                // The points' own device ID: any text up to the limit, or none.
                if run.device_id.chars().count() > MAX_RUN_DEVICE_ID || run.from_ms > run.to_ms {
                    return Err("invalid purged run".into());
                }
                tx.execute(
                    "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES (?1, ?2, ?3)",
                    params![run.device_id, run.from_ms, run.to_ms],
                )
                .map_err(err)?;
            }
        }
        Effects::Input {
            points,
            flags: changes,
            watch_privacy_gaps,
        } => {
            for p in points {
                valid_point(p)?;
                let k = key(p);
                let suppressed: Option<i64> = tx
                    .query_row(
                        "SELECT 1 FROM deleted_keys WHERE device_id=?1 AND ts_ms=?2 AND source=?3",
                        params![k.device_id, k.ts_ms, k.source],
                        |r| r.get(0),
                    )
                    .optional()
                    .map_err(err)?;
                if suppressed.is_some() || !insert_point(tx, p).map_err(err)? {
                    return Err("input key suppressed or already present".into());
                }
            }
            flags(tx, changes)?;
            for gap in watch_privacy_gaps {
                if !crate::store::points::is_run_token(&gap.device_id) {
                    return Err("invalid Watch privacy gap owner".into());
                }
                tx.execute(
                    "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES (?1, ?2)",
                    params![gap.device_id, gap.after_ms],
                )
                .map_err(err)?;
            }
        }
    }
    Ok(())
}

fn receipt_key(key: &super::PointKey) -> Key {
    Key {
        device_id: key.device_id.clone(),
        ts_ms: key.ts_ms,
        source: key.source.clone(),
    }
}
fn receipt_flag(flag: &super::UndoFlag) -> FlagChange {
    FlagChange {
        key: Key {
            device_id: flag.device_id.clone(),
            ts_ms: flag.ts_ms,
            source: flag.source.clone(),
        },
        old_break: flag.old_break,
        old_keep: flag.old_keep,
        new_break: flag.new_break,
        new_keep: flag.new_keep,
    }
}

/// The journal and package as verified once for one stage.
struct Inputs {
    chain: Journal,
    base: VerifiedBase,
    /// Where the package's checkpoint stands in the chain.
    index: usize,
}

/// Verify the journal against `head` and the package against both. The staged copy is still
/// checked against this proof, so a package changed afterwards is refused.
fn verify_inputs(package: &Path, head: &TrustedHead, journal: &[u8]) -> Result<Inputs> {
    let chain = check_journal(head, journal)?;
    let base = check_package(package, head, journal)?;
    let index = chain
        .records
        .iter()
        .position(|r| r.state.is_settled() && record_hash(r) == base.committed_hash)
        .ok_or("base missing")?;
    Ok(Inputs { chain, base, index })
}

fn check_journal(head: &TrustedHead, journal: &[u8]) -> Result<Journal> {
    #[cfg(test)]
    tests::count(1, 0);
    verify_journal(Some(head), Some(journal)).map_err(|e| format!("held: {e:?}"))
}

/// The package check verifies the journal once more for itself.
fn check_package(package: &Path, head: &TrustedHead, journal: &[u8]) -> Result<VerifiedBase> {
    #[cfg(test)]
    tests::count(0, 1);
    crate::backup::recovery::verify(package, Some(head), Some(journal))
}

/// Derive every post-snapshot effect from the independently anchored journal and private deltas.
/// A generic journal frame has no replay evidence and therefore holds the entire stage.
pub fn stage_witnessed(
    package: &Path,
    head: &TrustedHead,
    journal: &[u8],
    delta_root: &Path,
    root: &Path,
    name: &str,
) -> Result<PathBuf> {
    let inputs = verify_inputs(package, head, journal)?;
    let mut revisions = Vec::new();
    let mut generation = inputs.base.generation;
    for record in inputs.chain.records[inputs.index + 1..]
        .iter()
        .filter(|r| matches!(r.state, RecordState::Committed))
    {
        let effects = if let Some(receipt) = &record.receipt {
            let key = |ts_ms| Key {
                device_id: "import".into(),
                ts_ms,
                source: receipt.source.clone(),
            };
            Effects::Deletion {
                removals: receipt
                    .removed
                    .iter()
                    .map(|&ts| Removal::ImportRun {
                        key: key(ts),
                        run: receipt.run.clone(),
                    })
                    .collect(),
                suppress: receipt.suppressed.iter().map(|&ts| key(ts)).collect(),
                flags: receipt.flags.iter().map(receipt_flag).collect(),
                purged_runs: Vec::new(),
            }
        } else if let Some(receipt) = &record.deletion_receipt {
            Effects::Deletion {
                removals: receipt
                    .removed
                    .iter()
                    .map(|k| Removal::Canonical {
                        key: receipt_key(k),
                    })
                    .collect(),
                suppress: receipt.suppressed.iter().map(receipt_key).collect(),
                flags: receipt.flags.iter().map(receipt_flag).collect(),
                purged_runs: receipt.purged_runs.clone(),
            }
        } else if let Some(receipt) = &record.input_receipt {
            // The receipt comes from the chain verified above; reverifying it per input would
            // make staging quadratic in the journal length.
            let delta = super::witness::read_committed_delta(delta_root, receipt).map_err(err)?;
            Effects::Input {
                points: delta.points,
                flags: delta.flags.iter().map(receipt_flag).collect(),
                watch_privacy_gaps: delta.watch_privacy_gaps,
            }
        } else if let Some(receipt) = &record.migration_receipt {
            // Staging migrates the copied image before replay and requires the base digest to
            // survive that, so a digest-transforming upgrade cannot be replayed in the chain.
            if !receipt.transforms.is_empty() {
                return Err(
                    "a schema upgrade that transformed the witnessed history cannot be \
                            replayed; stage from a package taken after it"
                        .into(),
                );
            }
            Effects::Migration
        } else if record.generation != generation {
            // Journal verification already requires a one-step generation bump with unchanged history.
            Effects::Activation
        } else {
            return Err("missing replay evidence for committed revision".into());
        };
        generation = record.generation;
        revisions.push(Revision {
            committed_hash: record_hash(record),
            effects,
        });
    }
    check_destination(root, name)?;
    stage_verified(package, &inputs, &revisions, root, name)
}

/// The unfinished stages a killed run left in `root`. Each holds a private copy of the history that
/// nothing else looks for, so the operator is told where they are.
pub fn abandoned_stages(root: &Path) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(root) else {
        return Vec::new();
    };
    let mut found: Vec<PathBuf> = entries
        .flatten()
        .filter(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with(PARTIAL_STAGE))
                && entry.file_type().is_ok_and(|kind| kind.is_dir())
        })
        .map(|entry| entry.path())
        .collect();
    found.sort();
    found
}

/// Stage a complete replay under `root/name`, with no replacement of an existing entry.
/// The sanitised image is not activated and must not be served.
pub fn stage(
    package: &Path,
    head: &TrustedHead,
    journal: &[u8],
    effects: &[Revision],
    root: &Path,
    name: &str,
) -> Result<PathBuf> {
    check_destination(root, name)?;
    // Verify before choosing a private stage, then check the copied image against that proof.
    let inputs = verify_inputs(package, head, journal)?;
    stage_verified(package, &inputs, effects, root, name)
}

fn check_destination(root: &Path, name: &str) -> Result<()> {
    if name.is_empty() || name.starts_with('.') || name.contains('/') {
        return Err("invalid stage name".into());
    }
    let canonical = fs::canonicalize(root).map_err(err)?;
    if canonical != root
        || !fs::symlink_metadata(root).map_err(err)?.is_dir()
        || fs::metadata(root).map_err(err)?.permissions().mode() & 0o077 != 0
    {
        return Err("unsafe stage root".into());
    }
    Ok(())
}

/// Replay `effects` onto a private copy of the verified package and publish it as `root/name`.
fn stage_verified(
    package: &Path,
    inputs: &Inputs,
    effects: &[Revision],
    root: &Path,
    name: &str,
) -> Result<PathBuf> {
    let Inputs { chain, base, index } = inputs;
    let base_record = &chain.records[*index];
    let records: Vec<_> = chain.records[*index + 1..]
        .iter()
        .filter(|r| matches!(r.state, RecordState::Committed))
        .collect();
    if records.len() != effects.len()
        || records
            .iter()
            .zip(effects)
            .any(|(r, e)| record_hash(r) != e.committed_hash || r.identity != base.identity)
    {
        return Err("incomplete or mismatched replay range".into());
    }
    let dir = root.join(format!("{PARTIAL_STAGE}{}", crate::auth::token::new_uuid()));
    fs::DirBuilder::new()
        .mode(0o700)
        .create(&dir)
        .map_err(err)?;
    let result = (|| {
        let db_path = dir.join("staged.sqlite");
        copy_replay_image(package, base, &db_path)?;
        let mut db = Connection::open(&db_path).map_err(err)?;
        crate::store::scrub_deletes(&db).map_err(err)?;
        let mut state =
            verify_binding_state(&mut db, base_record).map_err(|e| format!("held: {e:?}"))?;
        let mode: String = db
            .pragma_update_and_check(None, "journal_mode", "DELETE", |row| row.get(0))
            .map_err(err)?;
        if !mode.eq_ignore_ascii_case("delete") {
            return Err("stage requires a self-contained SQLite image".into());
        }
        db.pragma_update(None, "synchronous", "FULL").map_err(err)?;
        if crate::store::migrations::migrate(&mut db).map_err(err)? > 0 {
            state = verify_binding_state(&mut db, base_record)
                .map_err(|e| format!("held after stage migration: {e:?}"))?;
        }
        let tx = db.transaction().map_err(err)?;
        let mut generation = base.generation;
        for (record, revision) in records.iter().zip(effects) {
            if matches!(revision.effects, Effects::Activation) != (record.generation != generation)
            {
                return Err("replayed generation mismatch".into());
            }
            // The base was proved by a full scan; each revision updates that state from the rows
            // it changed, and the sanitised result is rescanned in full below.
            let capture = ChangeCapture::begin(&tx).map_err(err)?;
            apply(&tx, &revision.effects)?;
            capture.finish(&tx, &mut state).map_err(err)?;
            if state.digest() != record.digest {
                return Err("replayed digest mismatch".into());
            }
            let n = tx
                .execute(
                    "UPDATE recovery_state SET revision=?1,digest=?2,generation=?3 \
                 WHERE singleton=1 AND identity=?4 AND generation=?5",
                    params![
                        i64::try_from(record.revision).map_err(err)?,
                        record.digest,
                        i64::try_from(record.generation).map_err(err)?,
                        record.identity,
                        i64::try_from(generation).map_err(err)?
                    ],
                )
                .map_err(err)?;
            if n != 1 {
                return Err("marker mismatch".into());
            }
            generation = record.generation;
        }
        // Only the private copy is changed. Copied grants and caches are outside the
        // witnessed logical history and cannot be trusted after a restore.
        tx.execute_batch(
            "DELETE FROM invitations; DELETE FROM devices; DELETE FROM hub_secret;
             DELETE FROM tiles; DELETE FROM day_line_boxes; DELETE FROM day_geometry;
             DELETE FROM day_summary; DELETE FROM day_bounds; DELETE FROM day_index;
             UPDATE tile_cache_state SET tile_rows=0, tile_bytes=0, last_stored=0;
             INSERT INTO day_index (day, point_count, generation)
             SELECT day, count(*), 1 FROM points GROUP BY day;",
        )
        .map_err(err)?;
        let days: Vec<String> = {
            let mut stmt = tx.prepare("SELECT day FROM day_index").map_err(err)?;
            let rows = stmt.query_map([], |r| r.get(0)).map_err(err)?;
            rows.collect::<rusqlite::Result<_>>().map_err(err)?
        };
        crate::store::tiles::retake_bounds_batch(&tx, days.iter().map(String::as_str))
            .map_err(err)?;
        let final_record = records.last().copied().unwrap_or(base_record);
        if logical_digest(&tx).map_err(err)? != final_record.digest {
            return Err("sanitised digest mismatch".into());
        }
        tx.commit().map_err(err)?;
        // The package may itself hold deleted rows in its free space.
        db.execute_batch("VACUUM").map_err(err)?;
        db.close().map_err(|(_, e)| err(e))?;
        File::open(&dir).and_then(|f| f.sync_all()).map_err(err)?;
        let lock = File::open(root).map_err(err)?;
        lock.lock().map_err(err)?;
        let target = root.join(name);
        match fs::symlink_metadata(&target) {
            Ok(_) => return Err("stage already exists".into()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(err(e)),
        }
        fs::rename(&dir, &target).map_err(err)?;
        File::open(root).and_then(|f| f.sync_all()).map_err(err)?;
        Ok(target)
    })();
    if result.is_err() {
        let _ = fs::remove_dir_all(&dir);
    }
    result
}

/// The checks the public entry points run, and that sharing them lets no changed input through.
/// Synthetic history only.
#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;
    use crate::recovery::{
        crash_tests::{Fixture, cli, fixture, private_dir},
        witness::Witness,
    };

    thread_local! {
        static CHECKS: Cell<(u32, u32)> = const { Cell::new((0, 0)) };
    }

    pub(super) fn count(journal: u32, package: u32) {
        CHECKS.with(|c| c.set((c.get().0 + journal, c.get().1 + package)));
    }

    /// The journal and package checks this thread made since the last call.
    fn checks() -> (u32, u32) {
        CHECKS.with(|c| c.replace((0, 0)))
    }

    struct Case {
        f: Fixture,
        package: PathBuf,
        out: PathBuf,
        head: TrustedHead,
        journal: Vec<u8>,
        delta: PathBuf,
    }

    /// A package from before one accepted input.
    fn case() -> Case {
        let f = fixture();
        let (packages, out) = (f.dir.join("packages"), f.dir.join("stages"));
        private_dir(&packages);
        private_dir(&out);
        cli(&f, &["snapshot", packages.to_str().unwrap(), "base"]).unwrap();
        let mut conn = Connection::open(&f.database).unwrap();
        let mut witness = Witness::lock(&f.recovery.authority, &f.recovery.journal, &conn)
            .unwrap()
            .with_records(&f.recovery.deltas)
            .unwrap();
        let point = NewPoint {
            device_id: "phone-synthetic".into(),
            ts_ms: 1,
            utc_offset_min: 0,
            lat: 47.5,
            lon: 19.04,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 1.5,
            course: 90.0,
            source: crate::store::points::Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        };
        let receipt = witness
            .accept_input(&mut conn, &f.recovery.deltas, "input-1", &[point])
            .unwrap();
        let (head, journal) = witness.proof(&mut conn).unwrap();
        Case {
            package: packages.join("base"),
            delta: f.recovery.deltas.join(receipt.delta_digest),
            out,
            head,
            journal,
            f,
        }
    }

    impl Case {
        fn witnessed(&self, name: &str) -> Result<PathBuf> {
            stage_witnessed(
                &self.package,
                &self.head,
                &self.journal,
                &self.f.recovery.deltas,
                &self.out,
                name,
            )
        }

        fn given(&self, effects: &[Revision], name: &str) -> Result<PathBuf> {
            stage(
                &self.package,
                &self.head,
                &self.journal,
                effects,
                &self.out,
                name,
            )
        }

        /// The one later revision, with `effects`.
        fn revision(&self, effects: Effects) -> [Revision; 1] {
            [Revision {
                committed_hash: self.head.committed_hash.clone(),
                effects,
            }]
        }

        fn nothing_left(&self, name: &str) {
            assert!(!self.out.join(name).exists(), "{name}");
            assert_eq!(abandoned_stages(&self.out), Vec::<PathBuf>::new());
        }
    }

    fn no_change() -> Effects {
        Effects::Input {
            points: Vec::new(),
            flags: Vec::new(),
            watch_privacy_gaps: Vec::new(),
        }
    }

    #[test]
    fn each_public_entry_point_checks_the_journal_and_the_package_once() {
        let case = case();
        checks();
        case.witnessed("witnessed").unwrap();
        assert_eq!(checks(), (1, 1));
        // The effects are wrong, which only the replay after verification can tell.
        let error = case
            .given(&case.revision(no_change()), "given")
            .unwrap_err();
        assert_eq!(error, "replayed digest mismatch");
        assert_eq!(checks(), (1, 1));
        case.nothing_left("given");
    }

    /// Missing evidence, a mismatched state and a changed package are all still refused.
    #[test]
    fn both_entry_points_still_refuse_bad_inputs_and_leave_no_partial_stage() {
        let case = case();
        assert_eq!(
            case.given(&[], "short").unwrap_err(),
            "incomplete or mismatched replay range"
        );
        case.nothing_left("short");
        assert_eq!(
            case.given(&case.revision(Effects::Activation), "state")
                .unwrap_err(),
            "replayed generation mismatch"
        );
        case.nothing_left("state");

        let delta = fs::read(&case.delta).unwrap();
        fs::remove_file(&case.delta).unwrap();
        let error = case.witnessed("missing").unwrap_err();
        assert!(error.contains("is missing"), "{error}");
        case.nothing_left("missing");
        fs::write(&case.delta, delta).unwrap();
        fs::set_permissions(&case.delta, fs::Permissions::from_mode(0o600)).unwrap();

        let image = case.package.join("snapshot.sqlite");
        let mut bytes = fs::read(&image).unwrap();
        bytes.push(0);
        fs::write(&image, bytes).unwrap();
        for error in [
            case.witnessed("changed").unwrap_err(),
            case.given(&case.revision(no_change()), "changed")
                .unwrap_err(),
        ] {
            assert_eq!(error, "manifest or byte digest mismatch");
        }
        case.nothing_left("changed");
    }

    /// The package is verified once, so the copy must catch a change made after that.
    #[test]
    fn a_package_changed_after_verification_is_refused_at_the_copy() {
        let case = case();
        let inputs = verify_inputs(&case.package, &case.head, &case.journal).unwrap();
        let image = case.package.join("snapshot.sqlite");
        let mut bytes = fs::read(&image).unwrap();
        bytes.push(0);
        fs::write(&image, bytes).unwrap();
        let error = stage_verified(
            &case.package,
            &inputs,
            &case.revision(no_change()),
            &case.out,
            "late",
        )
        .unwrap_err();
        assert_eq!(error, "copied image digest mismatch");
        case.nothing_left("late");
    }
}
