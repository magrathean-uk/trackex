//! Local witness publication. Provision two private, canonical, non-nested roots on independently
//! protected rollback domains. Local filesystem checks cannot prove independence, host-loss
//! survival, or freshness of either domain; those are deployment preconditions.
//!
//! Every process must use this lock for the entire admitted operation and all writes. The caller
//! must also exclude writers that do not use it. This module does not activate restores.

use super::{Journal, Record, RecordState, TrustedHead, admit, logical_digest, record_hash};
use rusqlite::{Connection, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
};

#[derive(Debug)]
pub struct Error(pub String);
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for Error {}
fn err(e: impl std::fmt::Display) -> Error {
    Error(e.to_string())
}

type Result<T> = std::result::Result<T, Error>;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Authority {
    version: u32,
    head: TrustedHead,
    // The complete expected prepare is independently durable before the journal can change.
    pending: Option<Record>,
    enrolling: bool,
}

pub struct Witness {
    authority: PathBuf,
    journal: PathBuf,
    db_path: PathBuf,
    _lock: File,
}

impl Witness {
    /// Both roots must be explicitly provisioned private directories, and the DB must live in the
    /// journal root. Lock is non-blocking; the caller retries only after the current owner exits.
    pub fn lock(authority: &Path, journal: &Path, conn: &Connection) -> Result<Self> {
        let a = private_root(authority)?;
        let j = private_root(journal)?;
        if a.starts_with(&j) || j.starts_with(&a) {
            return Err(err("roots overlap"));
        }
        let db_path = durable_db(conn, &j)?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(a.join("witness.lock"))
            .map_err(err)?;
        if !lock.metadata().map_err(err)?.is_file()
            || lock.metadata().map_err(err)?.permissions().mode() & 0o077 != 0
        {
            return Err(err("unsafe lock"));
        }
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err(err("witness lock unavailable"));
        }
        Ok(Self {
            authority: a,
            journal: j,
            db_path,
            _lock: lock,
        })
    }

    /// Freshness must be attested by the provisioner: existing empty legacy databases cannot be
    /// distinguished from a newly created database by inspecting SQLite. No legacy adoption here.
    pub fn enrol_fresh(
        &mut self,
        conn: &mut Connection,
        freshly_created: bool,
    ) -> Result<TrustedHead> {
        self.check_db(conn)?;
        if !freshly_created
            || has_artifacts(&self.authority, "authority.json")?
            || has_artifacts(&self.journal, "journal.json")?
        {
            return Err(err("not a fresh unprovisioned database"));
        }
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(err)?;
        let version: u32 = tx
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .map_err(err)?;
        if version != crate::store::migrations::LATEST {
            return Err(err("schema not current"));
        }
        for table in [
            "points",
            "deleted_keys",
            "devices",
            "invitations",
            "recovery_state",
            "day_geometry",
            "day_index",
            "day_summary",
            "day_line_boxes",
            "tiles",
        ] {
            // Tables differ by migration; the essential history and access tables must exist.
            let sql = format!("SELECT EXISTS(SELECT 1 FROM {table} LIMIT 1)");
            if tx
                .query_row(&sql, [], |r| r.get::<_, bool>(0))
                .map_err(err)?
            {
                return Err(err("database is not empty"));
            }
        }
        let identity = crate::auth::token::new_uuid();
        let digest = logical_digest(&tx).map_err(err)?;
        let genesis = Record {
            identity: identity.clone(),
            generation: 0,
            revision: 0,
            predecessor: None,
            digest: digest.clone(),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
        };
        let hash = record_hash(&genesis);
        let head = TrustedHead {
            identity,
            generation: 0,
            revision: 0,
            committed_hash: hash.clone(),
            journal_tip: hash,
        };
        let mut auth = Authority {
            version: 1,
            head: head.clone(),
            pending: None,
            enrolling: true,
        };
        // An interrupted enrolment is deliberately never auto-completed or silently retried.
        self.write_authority(&auth)?;
        self.write_journal(&Journal {
            version: 1,
            records: vec![genesis],
        })?;
        tx.execute(
            "INSERT INTO recovery_state VALUES (1,?1,0,0,?2)",
            (&head.identity, &digest),
        )
        .map_err(err)?;
        tx.commit().map_err(err)?;
        sync_database_parent(&self.db_path)?;
        auth.enrolling = false;
        self.write_authority(&auth)?;
        Ok(head)
    }

    /// Read and admit under the lock. A held or malformed authority is never treated as new.
    pub fn read(&self, conn: &mut Connection) -> Result<TrustedHead> {
        self.proof(conn).map(|(head, _)| head)
    }

    /// Return the same journal bytes admitted against the current independent authority.
    pub fn proof(&self, conn: &mut Connection) -> Result<(TrustedHead, Vec<u8>)> {
        self.check_db(conn)?;
        let auth = self.read_authority()?;
        if auth.enrolling || auth.pending.is_some() {
            return Err(err("witness held"));
        }
        let bytes = read_private(&self.journal.join("journal.json"))?;
        let head = admit(conn, Some(&auth.head), Some(&bytes))
            .map_err(|e| err(format!("admission held: {e:?}")))?;
        Ok((head, bytes))
    }

    /// Apply caller-authorised changes in one SQLite transaction. The caller must not perform
    /// transaction control or external effects inside `change`.
    pub fn issue<F>(&mut self, conn: &mut Connection, change: F) -> Result<TrustedHead>
    where
        F: FnOnce(&Transaction<'_>) -> rusqlite::Result<()>,
    {
        self.issue_with_receipt(conn, |tx, _, _| {
            change(tx).map_err(err)?;
            Ok((None, None))
        })
    }

    fn issue_with_receipt<F>(&mut self, conn: &mut Connection, change: F) -> Result<TrustedHead>
    where
        F: FnOnce(
            &Transaction<'_>,
            u64,
            u64,
        ) -> Result<(
            Option<super::ImportUndoReceipt>,
            Option<super::DeletionReceipt>,
        )>,
    {
        let (head, bytes) = self.proof(conn)?;
        let mut journal: Journal = serde_json::from_slice(&bytes).map_err(err)?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(err)?;
        let revision = head
            .revision
            .checked_add(1)
            .filter(|v| *v <= i64::MAX as u64)
            .ok_or_else(|| err("revision exhausted"))?;
        let (receipt, deletion_receipt) = change(&tx, head.revision, revision)?;
        let digest = logical_digest(&tx).map_err(err)?;
        let predecessor_digest = &journal
            .records
            .last()
            .ok_or_else(|| err("empty journal"))?
            .digest;
        let changed = tx.execute(
            "UPDATE recovery_state SET revision=?1,digest=?2 WHERE singleton=1 AND identity=?3 AND generation=?4 AND revision=?5 AND digest=?6",
            rusqlite::params![revision as i64, &digest, &head.identity, head.generation as i64, head.revision as i64, predecessor_digest],
        ).map_err(err)?;
        if changed != 1 {
            return Err(err("predecessor marker changed"));
        }
        let prepare = Record {
            identity: head.identity.clone(),
            generation: head.generation,
            revision,
            predecessor: Some(head.committed_hash.clone()),
            digest: digest.clone(),
            state: RecordState::Prepared,
            receipt,
            deletion_receipt,
        };
        let mut held = head.clone();
        held.journal_tip = record_hash(&prepare);
        let mut auth = Authority {
            version: 1,
            head: held,
            pending: Some(prepare.clone()),
            enrolling: false,
        };
        self.write_authority(&auth)?;
        journal.records.push(prepare.clone());
        self.write_journal(&journal)?;
        tx.commit().map_err(err)?;
        sync_database_parent(&self.db_path)?;
        let commit = committed(&prepare);
        journal.records.push(commit.clone());
        self.write_journal(&journal)?;
        auth.head = settled(&commit);
        auth.pending = None;
        self.write_authority(&auth)?;
        Ok(auth.head)
    }

    /// Issue a run-scoped undo, or return its previously settled exact outcome.
    /// The witness lock must exclude all other writers for the entire call.
    pub fn import_undo(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        set: &crate::api::delete_keys::KeySet,
    ) -> Result<super::ImportUndoReceipt> {
        if !crate::store::points::is_run_token(operation_id)
            || !crate::store::points::is_run_token(&set.run)
            || !set.source.is_import()
            || set.ts_ms.is_empty()
            || set.ts_ms.len() > crate::api::delete_keys::MAX_KEYS
            || !set
                .ts_ms
                .iter()
                .copied()
                .all(crate::api::delete_keys::valid_utc_key_millis)
        {
            return Err(err("invalid undo request"));
        }
        let mut requested = set.ts_ms.clone();
        requested.sort_unstable();
        requested.dedup();
        let matches_request = |r: &super::ImportUndoReceipt| {
            r.operation_id == operation_id
                && r.source == set.source.as_str()
                && r.run == set.run
                && r.requested == requested
        };
        self.check_db(conn)?;
        let auth = self.read_authority()?;
        if let Some(pending) = &auth.pending {
            if !pending.receipt.as_ref().is_some_and(&matches_request) {
                return Err(err("different pending operation"));
            }
            self.resume(conn)?;
        }
        let (_, bytes) = self.proof(conn)?;
        let journal: Journal = serde_json::from_slice(&bytes).map_err(err)?;
        for record in &journal.records {
            if matches!(record.state, RecordState::Committed) {
                if record
                    .deletion_receipt
                    .as_ref()
                    .is_some_and(|r| r.operation_id == operation_id)
                {
                    return Err(err("operation ID reused"));
                }
                if let Some(receipt) = &record.receipt {
                    if receipt.operation_id == operation_id {
                        if !matches_request(receipt) {
                            return Err(err("operation ID reused"));
                        }
                        // A previous publication can fail after rename but before directory sync.
                        File::open(&self.authority)
                            .and_then(|dir| dir.sync_all())
                            .map_err(err)?;
                        return Ok(receipt.clone());
                    }
                }
            }
        }
        let mut outcome = None;
        self.issue_with_receipt(conn, |tx, cutoff, revision| {
            let effects = crate::api::delete_keys::delete_keys_tx(tx, set).map_err(err)?;
            let receipt = super::ImportUndoReceipt {
                operation_id: operation_id.to_owned(),
                source: set.source.as_str().into(),
                run: set.run.clone(),
                requested: requested.clone(),
                cutoff,
                revision,
                removed: effects.removed,
                suppressed: effects.suppressed,
                kept: effects.kept,
                flags: effects.flags,
            };
            outcome = Some(receipt.clone());
            Ok((Some(receipt), None))
        })?;
        outcome.ok_or_else(|| err("missing undo receipt"))
    }

    /// Capture a day deletion against the witnessed state using a stable caller operation ID.
    pub fn delete_day(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        day: &str,
    ) -> Result<super::DeletionReceipt> {
        if crate::geo::parse_date(day).is_none() {
            return Err(err("invalid day"));
        }
        let digest = request_digest(b"day", day.as_bytes());
        self.delete_with_proof(conn, operation_id, &digest, |tx| {
            crate::api::delete::delete_day_tx(tx, day)
        })
    }

    /// Capture an area deletion without retaining its circle in the independent journal.
    pub fn delete_area(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        circle: &crate::api::delete::Circle,
    ) -> Result<super::DeletionReceipt> {
        if !(-90.0..=90.0).contains(&circle.lat)
            || !(-180.0..=180.0).contains(&circle.lon)
            || !(crate::api::delete::MIN_RADIUS_M..=crate::api::delete::MAX_RADIUS_M)
                .contains(&circle.radius_m)
        {
            return Err(err("invalid circle"));
        }
        let mut canonical = Vec::new();
        for value in [circle.lat, circle.lon, circle.radius_m] {
            canonical.extend_from_slice(
                &(if value == 0.0 { 0.0f64 } else { value })
                    .to_bits()
                    .to_be_bytes(),
            );
        }
        let digest = request_digest(b"area", &canonical);
        self.delete_with_proof(conn, operation_id, &digest, |tx| {
            crate::api::delete::delete_area_tx(tx, circle)
        })
    }

    fn delete_with_proof<F>(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        digest: &str,
        change: F,
    ) -> Result<super::DeletionReceipt>
    where
        F: FnOnce(
            &Transaction<'_>,
        ) -> std::result::Result<
            crate::api::delete::DeleteEffects,
            crate::store::StoreError,
        >,
    {
        if !crate::store::points::is_run_token(operation_id) {
            return Err(err("invalid operation ID"));
        }
        let matches = |r: &super::DeletionReceipt| {
            r.operation_id == operation_id && r.request_digest == digest
        };
        self.check_db(conn)?;
        if let Some(pending) = self.read_authority()?.pending {
            if !pending.deletion_receipt.as_ref().is_some_and(&matches) {
                return Err(err("different pending operation"));
            }
            self.resume(conn)?;
        }
        let (_, bytes) = self.proof(conn)?;
        let journal: Journal = serde_json::from_slice(&bytes).map_err(err)?;
        for record in &journal.records {
            if matches!(record.state, RecordState::Committed) {
                if record
                    .receipt
                    .as_ref()
                    .is_some_and(|r| r.operation_id == operation_id)
                {
                    return Err(err("operation ID reused"));
                }
                if let Some(receipt) = &record.deletion_receipt {
                    if receipt.operation_id == operation_id {
                        if !matches(receipt) {
                            return Err(err("operation ID reused"));
                        }
                        File::open(&self.authority)
                            .and_then(|dir| dir.sync_all())
                            .map_err(err)?;
                        return Ok(receipt.clone());
                    }
                }
            }
        }
        let mut outcome = None;
        self.issue_with_receipt(conn, |tx, cutoff, revision| {
            let effects = change(tx).map_err(err)?;
            let removed = effects.removed.clone();
            let suppressed = effects.suppressed.clone();
            let flags = effects.flags();
            let receipt = super::DeletionReceipt {
                operation_id: operation_id.to_owned(),
                request_digest: digest.to_owned(),
                cutoff,
                revision,
                removed,
                suppressed,
                flags,
            };
            outcome = Some(receipt.clone());
            Ok((None, Some(receipt)))
        })?;
        outcome.ok_or_else(|| err("missing deletion receipt"))
    }

    /// Finish only the exact independently published prepare with matching committed SQLite state.
    /// A predecessor alone, or a missing prepare, cannot prove whether an operation took effect.
    pub fn resume(&mut self, conn: &mut Connection) -> Result<TrustedHead> {
        self.check_db(conn)?;
        let mut auth = self.read_authority()?;
        if auth.enrolling {
            if auth.pending.is_some() || auth.head.revision != 0 || auth.head.generation != 0 {
                return Err(err("invalid enrolment witness"));
            }
            let journal = self.read_journal()?;
            if journal.records.len() != 1 {
                return Err(err("invalid enrolment journal"));
            }
            let bytes = serde_json::to_vec(&journal).map_err(err)?;
            admit(conn, Some(&auth.head), Some(&bytes))
                .map_err(|e| err(format!("enrolment held: {e:?}")))?;
            seal_interrupted_database(conn, &self.db_path)?;
            sync_journal(&self.journal)?;
            auth.enrolling = false;
            self.write_authority(&auth)?;
            return Ok(auth.head);
        }
        let prepare = auth
            .pending
            .clone()
            .ok_or_else(|| err("no pending revision"))?;
        if !matches!(prepare.state, RecordState::Prepared)
            || prepare.identity != auth.head.identity
            || prepare.generation != auth.head.generation
            || auth.head.revision.checked_add(1) != Some(prepare.revision)
            || prepare.predecessor.as_deref() != Some(auth.head.committed_hash.as_str())
            || record_hash(&prepare) != auth.head.journal_tip
        {
            return Err(err("invalid independent prepare"));
        }
        let mut journal = self.read_journal()?;
        let commit = committed(&prepare);
        let expected_prepare = record_hash(&prepare);
        let expected_commit = record_hash(&commit);
        let tail = journal.records.last().ok_or_else(|| err("empty journal"))?;
        let tail_hash = record_hash(tail);
        if tail_hash == expected_prepare {
            journal.records.push(commit.clone());
        } else if tail_hash != expected_commit
            || journal.records.len() < 2
            || record_hash(&journal.records[journal.records.len() - 2]) != expected_prepare
        {
            return Err(err("missing or forked prepare"));
        }
        let settled_head = settled(&commit);
        let bytes = serde_json::to_vec(&journal).map_err(err)?;
        // Validates the entire chain and the exact durable marker and logical state before writing.
        admit(conn, Some(&settled_head), Some(&bytes))
            .map_err(|e| err(format!("resume held: {e:?}")))?;
        seal_interrupted_database(conn, &self.db_path)?;
        if tail_hash == expected_prepare {
            self.write_journal(&journal)?;
        } else {
            sync_journal(&self.journal)?;
        }
        auth.head = settled_head.clone();
        auth.pending = None;
        self.write_authority(&auth)?;
        Ok(settled_head)
    }

    fn check_db(&self, conn: &Connection) -> Result<()> {
        if durable_db(conn, &self.journal)? != self.db_path {
            return Err(err("witness bound to a different database"));
        }
        Ok(())
    }

    fn read_authority(&self) -> Result<Authority> {
        let a: Authority =
            serde_json::from_slice(&read_private(&self.authority.join("authority.json"))?)
                .map_err(err)?;
        if a.version != 1 {
            return Err(err("unknown authority version"));
        }
        Ok(a)
    }
    fn read_journal(&self) -> Result<Journal> {
        serde_json::from_slice(&read_private(&self.journal.join("journal.json"))?).map_err(err)
    }
    fn write_authority(&self, a: &Authority) -> Result<()> {
        publish(
            &self.authority,
            "authority.json",
            &serde_json::to_vec(a).map_err(err)?,
        )
    }
    fn write_journal(&self, j: &Journal) -> Result<()> {
        publish(
            &self.journal,
            "journal.json",
            &serde_json::to_vec(j).map_err(err)?,
        )
    }
}
fn request_digest(kind: &[u8], request: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    hash.update(b"trackex-deletion-request-v1\0");
    hash.update(kind);
    hash.update(b"\0");
    hash.update(request);
    super::hex(&hash.finalize())
}

fn committed(p: &Record) -> Record {
    Record {
        identity: p.identity.clone(),
        generation: p.generation,
        revision: p.revision,
        predecessor: Some(record_hash(p)),
        digest: p.digest.clone(),
        state: RecordState::Committed,
        receipt: p.receipt.clone(),
        deletion_receipt: p.deletion_receipt.clone(),
    }
}
fn settled(c: &Record) -> TrustedHead {
    let hash = record_hash(c);
    TrustedHead {
        identity: c.identity.clone(),
        generation: c.generation,
        revision: c.revision,
        committed_hash: hash.clone(),
        journal_tip: hash,
    }
}
fn private_root(path: &Path) -> Result<PathBuf> {
    let canonical = fs::canonicalize(path).map_err(err)?;
    if canonical != path
        || !canonical.is_dir()
        || fs::metadata(&canonical).map_err(err)?.permissions().mode() & 0o077 != 0
    {
        return Err(err("root must be canonical and private"));
    }
    Ok(canonical)
}
fn durable_db(conn: &Connection, root: &Path) -> Result<PathBuf> {
    if !conn.is_autocommit() {
        return Err(err("database transaction already open"));
    }
    let path: String = conn
        .query_row(
            "SELECT file FROM pragma_database_list WHERE name='main'",
            [],
            |r| r.get(0),
        )
        .map_err(err)?;
    if path.is_empty() {
        return Err(err("database must be persistent under journal root"));
    }
    let path = fs::canonicalize(path).map_err(err)?;
    if !path.starts_with(root) {
        return Err(err("database must be persistent under journal root"));
    }
    let mode: String = conn
        .pragma_query_value(None, "journal_mode", |r| r.get(0))
        .map_err(err)?;
    let sync: i64 = conn
        .pragma_query_value(None, "synchronous", |r| r.get(0))
        .map_err(err)?;
    if matches!(mode.to_ascii_lowercase().as_str(), "off" | "memory") || sync < 2 {
        return Err(err("database durability disabled"));
    }
    Ok(path)
}

// A visible commit after process interruption may still be in the OS cache. Let SQLite
// checkpoint the WAL so the connection retains ownership of its database descriptors and locks.
// In rollback mode FULL syncs database pages before invalidating its journal.
fn seal_interrupted_database(conn: &Connection, path: &Path) -> Result<()> {
    let mode: String = conn
        .pragma_query_value(None, "journal_mode", |row| row.get(0))
        .map_err(err)?;
    if mode.eq_ignore_ascii_case("wal") {
        let (busy, frames, copied): (i64, i64, i64) = conn
            .query_row("PRAGMA main.wal_checkpoint(FULL)", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .map_err(err)?;
        if busy != 0 || frames < 0 || frames != copied {
            return Err(err("SQLite WAL checkpoint incomplete"));
        }
    } else {
        let mut sidecar = path.as_os_str().to_owned();
        sidecar.push("-journal");
        match OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(Path::new(&sidecar))
        {
            Ok(file) => {
                if !file.metadata().map_err(err)?.is_file() {
                    return Err(err("unsafe SQLite recovery file"));
                }
                file.sync_all().map_err(err)?;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(err(e)),
        }
    }
    sync_database_parent(path)
}

// FULL rollback mode does not guarantee that a journal unlink was synced.
fn sync_database_parent(path: &Path) -> Result<()> {
    let parent = path.parent().ok_or_else(|| err("database has no parent"))?;
    File::open(parent)
        .and_then(|dir| dir.sync_all())
        .map_err(err)
}

fn sync_journal(root: &Path) -> Result<()> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(root.join("journal.json"))
        .map_err(err)?;
    let meta = file.metadata().map_err(err)?;
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 {
        return Err(err("unsafe witness file"));
    }
    file.sync_all().map_err(err)?;
    File::open(root).and_then(|d| d.sync_all()).map_err(err)
}
fn read_private(path: &Path) -> Result<Vec<u8>> {
    let mut f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(err)?;
    let meta = f.metadata().map_err(err)?;
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 {
        return Err(err("unsafe witness file"));
    }
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes).map_err(err)?;
    Ok(bytes)
}
fn publish(root: &Path, name: &str, bytes: &[u8]) -> Result<()> {
    let temp = root.join(format!(".{}-{}", name, crate::auth::token::new_uuid()));
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&temp)
        .map_err(err)?;
    let result = (|| {
        f.write_all(bytes).map_err(err)?;
        f.sync_all().map_err(err)?;
        fs::rename(&temp, root.join(name)).map_err(err)?;
        File::open(root).and_then(|d| d.sync_all()).map_err(err)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

fn has_artifacts(root: &Path, name: &str) -> Result<bool> {
    for entry in fs::read_dir(root).map_err(err)? {
        let name_os = entry.map_err(err)?.file_name();
        let candidate = name_os.to_string_lossy();
        if candidate == name || candidate.starts_with(&format!(".{name}-")) {
            return Ok(true);
        }
    }
    Ok(false)
}
