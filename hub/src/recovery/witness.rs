//! Local witness publication and offline restore activation. Provision two private, canonical,
//! non-nested roots on independently protected rollback domains. Local filesystem checks cannot
//! prove independence, host-loss survival, or freshness of either domain; those are deployment
//! preconditions.
//!
//! Every process must use this lock for the entire admitted operation and all writes. The caller
//! must also exclude writers that do not use it. Restore activation keeps admission held until the
//! exact independently reserved candidate is published and its journal commit is durable.

mod evidence;
mod interrupted;

pub use evidence::PrunedDeltas;

use super::{
    ChainTip, ChangeCapture, DeletionReceiptSummary, Held, Journal, MigrationReceipt, Operation,
    Record, RecordState, StateAccumulator, TrustedHead, admit, committed_operation, hex,
    logical_digest, record_hash, state_accumulator, verify_journal,
};
use crate::store::migrations::{self, DigestRule};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};

/// Archived version 1 authority and journal names written by [`Witness::reenrol_v1`].
pub const LEGACY_AUTHORITY: &str = "authority.v1.json";
pub const LEGACY_JOURNAL: &str = "journal.v1.json";

#[derive(Debug)]
pub struct Error(pub String);
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for Error {}
/// Why a fresh enrolment refuses a replay root that already holds records (HUB-12).
pub const USED_REPLAY_ROOT: &str = "the replay root already holds the records of a history; a new \
     hub needs an empty replay root, and an existing history is restored by staging and \
     activating a witnessed package";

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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    activation: Option<Activation>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Activation {
    id: String,
    previous: TrustedHead,
    candidate_name: String,
    candidate_hash: String,
}

/// How an interrupted ordinary revision was settled.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Settlement {
    /// SQLite held the prepare: the revision is committed and its receipt stands.
    Committed(TrustedHead),
    /// SQLite held the exact predecessor: the unacknowledged prepare is aborted.
    Aborted(TrustedHead),
}

/// Synthetic interruption points inside one revision's publication window (tests only).
pub(crate) mod fault {
    use super::Error;
    use std::path::Path;

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Step {
        BeforeJournalPrepare,
        /// The working journal holds the prepare and the replay record store does not.
        BeforeJournalReplica,
        BeforeSqliteCommit,
        /// The commit itself fails and SQLite rolls back.
        SqliteCommit,
        /// SQLite has committed and its directory is not synced yet.
        BeforeDatabaseSync,
        BeforeJournalCommit,
        BeforeSettledAuthority,
        /// An activation has made its private copy and the authority does not name it yet.
        BeforeReservation,
    }

    #[cfg(test)]
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Mode {
        /// The process dies here: nothing else runs, the open transaction is lost.
        Crash,
        /// The step fails with an error and the writer continues.
        Fail,
    }

    #[cfg(test)]
    static ARMED: std::sync::Mutex<Vec<(std::path::PathBuf, Step, Mode)>> =
        std::sync::Mutex::new(Vec::new());

    /// Arm one interruption for the database at `db` (canonical path); it fires once.
    #[cfg(test)]
    pub fn arm(db: &Path, step: Step, mode: Mode) {
        let db = std::fs::canonicalize(db).expect("canonical database");
        ARMED.lock().unwrap().push((db, step, mode));
    }

    #[cfg(test)]
    type Pause = (std::path::PathBuf, Step, std::sync::Arc<std::sync::Barrier>);

    #[cfg(test)]
    static PAUSED: std::sync::Mutex<Vec<Pause>> = std::sync::Mutex::new(Vec::new());

    /// Hold the writer of the database at `db` once at `step`: it meets the returned barrier when
    /// it arrives there and again before it goes on.
    #[cfg(test)]
    pub fn pause(db: &Path, step: Step) -> std::sync::Arc<std::sync::Barrier> {
        let db = std::fs::canonicalize(db).expect("canonical database");
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        PAUSED
            .lock()
            .unwrap()
            .push((db, step, std::sync::Arc::clone(&barrier)));
        barrier
    }

    #[cfg(test)]
    pub(super) fn hit(db: &Path, step: Step) -> Option<(Error, bool)> {
        let paused = {
            let mut paused = PAUSED.lock().unwrap();
            let index = paused.iter().position(|(d, s, _)| d == db && *s == step);
            index.map(|index| paused.remove(index).2)
        };
        if let Some(barrier) = paused {
            barrier.wait();
            barrier.wait();
        }
        let mut armed = ARMED.lock().unwrap();
        let index = armed.iter().position(|(d, s, _)| d == db && *s == step)?;
        let (_, _, mode) = armed.remove(index);
        Some((
            Error(format!("injected {mode:?} at {step:?}")),
            mode == Mode::Fail,
        ))
    }

    #[cfg(not(test))]
    #[inline(always)]
    pub(super) fn hit(_: &Path, _: Step) -> Option<(Error, bool)> {
        None
    }
}

/// Opaque in-process handle for a durably reserved activation. The reservation itself is kept
/// in the independent authority so it can be recovered after the process exits.
#[derive(Debug, Clone)]
pub struct ActivationTicket {
    id: String,
}

pub struct Witness {
    authority: PathBuf,
    journal: PathBuf,
    db_path: PathBuf,
    cache: Option<Arc<ProofCache>>,
    /// The deltas root whose `records` store replicates every journal record outside the
    /// database's rollback domain ([`super::records`]). Serving and offline commands set it.
    records: Option<PathBuf>,
    _lock: File,
}

/// Proof work already done by one serving process, reused only under the witness lock.
///
/// The journal entry keeps the exact verified bytes. A journal file with the identity, size and
/// change times it had when it was verified is not read again: the chain in memory is the one the
/// authority's current head was checked against, so a change those times could miss can only be
/// damage to the copy on disk, which the next write replaces. Any other file is read, and accepted
/// after a byte comparison, or when it was appended to, after verifying only its new records. The
/// state entry keeps the multiset hash proved for one SQLite file (device and inode), one marker
/// and one history change mark (the trigger-kept `history_changes` counter plus SQLite's schema
/// cookie, read in the same read transaction); a full scan runs again whenever the file, the
/// marker, the trusted record or the mark changes, so a history row changed in place by any
/// connection forces a full proof. Without a mark (counter missing or triggers not exactly the
/// released ones) the state is never reused. A failed scan is remembered for the same inputs, so
/// repeated requests against a held database cannot force repeated scans. Not covered: a deliberate
/// edit on a connection with triggers switched off (`SQLITE_DBCONFIG_ENABLE_TRIGGER`) by someone
/// with write access to the private database; the next full proof (start, settle, activation) sees
/// it. Writers in the same process update both entries after a durable commit and clear them before
/// any external publication, so an interrupted write never leaves a stale entry.
/// Offline commands use an uncached witness and always verify in full.
#[derive(Default)]
pub struct ProofCache {
    memo: Mutex<Memo>,
    /// The replay record store check for the verified chain ([`Witness::check_records`]).
    store: Mutex<Option<StoreMemo>>,
    full_scans: AtomicU64,
    verifications: AtomicU64,
    journal_reads: AtomicU64,
    store_listings: AtomicU64,
}

#[derive(Default)]
struct Memo {
    journal: Option<Arc<VerifiedJournal>>,
    /// The journal file that holds those bytes; `None` when the file has to be read again.
    journal_file: Option<FileMark>,
    state: Option<StateMemo>,
}

struct VerifiedJournal {
    head: TrustedHead,
    bytes: Vec<u8>,
    journal: Journal,
    tip: ChainTip,
}

/// One file as its metadata describes it. Every publication renames a new file into place, so its
/// inode changes too.
#[derive(Clone, Copy, PartialEq, Eq)]
struct FileMark {
    file: (u64, u64),
    size: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl FileMark {
    fn of(metadata: &fs::Metadata) -> Self {
        Self {
            file: (metadata.dev(), metadata.ino()),
            size: metadata.size(),
            modified: (metadata.mtime(), metadata.mtime_nsec()),
            changed: (metadata.ctime(), metadata.ctime_nsec()),
        }
    }
}

/// What the serving cache knows about the replay record store: the verified chain it was checked
/// against with that chain's record hashes and replica sizes, the names already checked and
/// covered, the names this process published since, and the store's content stamp read before that
/// listing or left by that publication, after which nothing needs reading again (`None` when the
/// store has no stamp or could not be read in full, so the next proof reads it again).
struct StoreMemo {
    journal: Arc<VerifiedJournal>,
    chain: HashMap<String, u64>,
    covered: HashSet<String>,
    /// Written and synced by this process, but covered only once the verified chain holds them.
    published: Vec<String>,
    stamp: Option<super::records::Stamp>,
    outcome: std::result::Result<(), String>,
}

#[derive(Clone)]
struct StateMemo {
    file: (u64, u64),
    /// Hash of the exact trusted record, so a settle or abort always forces a fresh scan even when
    /// an abort restates its predecessor's revision and digest.
    record: String,
    /// The history change mark the state was proved at ([`super::history_mark`]).
    mark: (i64, i64),
    /// An error records a full scan that disagreed with the record.
    state: std::result::Result<StateAccumulator, Held>,
}

impl ProofCache {
    /// Full logical-history scans performed through this cache.
    pub fn full_scans(&self) -> u64 {
        self.full_scans.load(Ordering::Relaxed)
    }

    /// Proofs requested through this cache, cached or not.
    pub fn verifications(&self) -> u64 {
        self.verifications.load(Ordering::Relaxed)
    }

    /// Times a proof read the working journal file.
    #[doc(hidden)]
    pub fn journal_reads(&self) -> u64 {
        self.journal_reads.load(Ordering::Relaxed)
    }

    /// Times a proof listed the replay record store.
    #[doc(hidden)]
    pub fn store_listings(&self) -> u64 {
        self.store_listings.load(Ordering::Relaxed)
    }

    fn memo(&self) -> std::sync::MutexGuard<'_, Memo> {
        self.memo.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// A proof bound to the current independent authority, journal and SQLite state.
struct Proved {
    head: TrustedHead,
    journal: Arc<VerifiedJournal>,
    state: StateAccumulator,
}

fn record_key(record: &Record) -> String {
    record_hash(record)
}

fn file_id(path: &Path) -> Result<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    let metadata = fs::metadata(path).map_err(err)?;
    Ok((metadata.dev(), metadata.ino()))
}

/// The records appended to `old` to give `new`, when both are compact serialisations of a
/// journal and `new` differs from `old` only by records added at the end.
fn appended_records(old: &[u8], new: &[u8]) -> Option<Vec<Record>> {
    let frame = old.len().checked_sub(2)?;
    if !old.ends_with(b"]}")
        || new.len() <= old.len()
        || !new.ends_with(b"]}")
        || !new.starts_with(&old[..frame])
        || new[frame] != b','
    {
        return None;
    }
    let mut tail = Vec::with_capacity(new.len() - frame);
    tail.push(b'[');
    tail.extend_from_slice(&new[frame + 1..new.len() - 2]);
    tail.push(b']');
    serde_json::from_slice(&tail).ok()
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
            cache: None,
            records: None,
            _lock: lock,
        })
    }

    /// Replicate every journal record this witness writes into `deltas` (a private root outside
    /// both witness roots), and rebuild a rolled-back journal from those records when staging and
    /// activating. Without it the journal exists only beside the database.
    pub fn with_records(mut self, deltas: &Path) -> Result<Self> {
        let root = private_root(deltas)?;
        if root.starts_with(&self.authority)
            || self.authority.starts_with(&root)
            || root.starts_with(&self.journal)
            || self.journal.starts_with(&root)
        {
            return Err(err("deltas root overlaps witness"));
        }
        self.records = Some(root);
        Ok(self)
    }

    /// Publish `records` to the replay record store before any authority settles on them.
    fn replicate(&self, records: &[&Record]) -> Result<()> {
        let Some(root) = &self.records else {
            return Ok(());
        };
        let published = super::records::publish(root, records);
        if let Some(cache) = &self.cache
            && let Some(memo) = cache
                .store
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .as_mut()
        {
            match &published {
                // Nothing else changed the store since the last proof, so its listing still holds
                // with these names added: the next proof need not list a store that only grows.
                Ok(Some(renewal)) if memo.stamp.is_some() && memo.stamp == renewal.before => {
                    memo.stamp = Some(renewal.after.clone());
                    memo.published
                        .extend(records.iter().map(|record| record_hash(record)));
                }
                Ok(None) => {}
                _ => memo.stamp = None,
            }
        }
        published.map(|_| ()).map_err(err)
    }

    /// Complete the replay record store from the journal proved against the current authority
    /// and SQLite state, for a history whose earlier revisions predate the store. Returns the
    /// number of records published.
    pub fn backfill_records(&self, conn: &mut Connection) -> Result<usize> {
        let root = self
            .records
            .as_ref()
            .ok_or_else(|| err("no replay record store configured"))?;
        let proved = self.prove(conn)?;
        super::records::backfill(root, &proved.journal.journal).map_err(err)
    }

    /// The verified chain for `head`: the local journal, or after a rollback of the database
    /// volume its prefix extended from the replay record store. With `whole_store`, any record of
    /// the head's identity the chain lacks also holds. `ending` holds records the store may not
    /// have yet: an interrupted prepare and the record that ends it.
    fn chain_to(
        &self,
        head: &TrustedHead,
        whole_store: bool,
        ending: &[Record],
    ) -> Result<(Journal, Vec<u8>)> {
        let local = self.local_journal()?;
        let (journal, bytes) =
            super::records::chain_to_head(self.records.as_deref(), local.as_deref(), ending, head)
                .map_err(err)?;
        if let (true, Some(root)) = (whole_store, &self.records) {
            super::records::check_store(root, head, &journal).map_err(err)?;
        }
        Ok((journal, bytes))
    }

    /// The working journal, or `None` when it is missing. Only a missing journal may be rebuilt
    /// from the store alone. One that is present but cannot be read may record history the
    /// authority lacks, so it holds.
    fn local_journal(&self) -> Result<Option<Vec<u8>>> {
        let path = self.journal.join("journal.json");
        match fs::symlink_metadata(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            _ => read_private(&path).map(Some).map_err(|e| {
                err(format!(
                    "the local replay journal is unreadable: {e}; recovery is held"
                ))
            }),
        }
    }

    /// [`Witness::lock`] for a serving process that reuses proof work through `cache`. Every
    /// writer of this database in the process must use the same cache and the witness lock.
    pub fn lock_cached(
        authority: &Path,
        journal: &Path,
        conn: &Connection,
        cache: Arc<ProofCache>,
    ) -> Result<Self> {
        let mut witness = Self::lock(authority, journal, conn)?;
        witness.cache = Some(cache);
        Ok(witness)
    }

    fn forget(&self) {
        if let Some(cache) = &self.cache {
            *cache.memo() = Memo::default();
        }
    }

    /// The working journal verified against `head`. The cached one is used without reading the file
    /// again when the file is the one it was read from or written to. The outer error is a file
    /// that cannot be read, the inner one a journal that does not prove the head.
    fn current_journal(
        &self,
        head: &TrustedHead,
    ) -> Result<std::result::Result<Arc<VerifiedJournal>, Held>> {
        let path = self.journal.join("journal.json");
        if let Some(cache) = &self.cache {
            let memo = cache.memo();
            if let (Some(journal), Some(file)) = (&memo.journal, memo.journal_file)
                && journal.head == *head
                && journal_file(&path) == Some(file)
            {
                return Ok(Ok(Arc::clone(journal)));
            }
        }
        let (bytes, file) = read_marked(&path)?;
        let verified = self.verified_journal(head, bytes);
        if let Some(cache) = &self.cache {
            cache.journal_reads.fetch_add(1, Ordering::Relaxed);
            if verified.is_ok() {
                cache.memo().journal_file = Some(file);
            }
        }
        Ok(verified)
    }

    /// Verify the journal bytes against `head`, reusing a cached verified prefix.
    fn verified_journal(
        &self,
        head: &TrustedHead,
        bytes: Vec<u8>,
    ) -> std::result::Result<Arc<VerifiedJournal>, Held> {
        let cached = self.cache.as_ref().and_then(|c| c.memo().journal.clone());
        if let Some(cached) = cached {
            if cached.head == *head && cached.bytes == bytes {
                return Ok(cached);
            }
            // A settle or abort is always verified in full, never as an appended tail.
            let appended = appended_records(&cached.bytes, &bytes).filter(|records| {
                !records
                    .iter()
                    .any(|r| matches!(r.state, RecordState::Aborted))
            });
            if let Some(appended) = appended {
                let mut tip = cached.tip.clone();
                if tip.extend(&appended).is_ok() && tip.check_head(head).is_ok() {
                    let mut journal = cached.journal.clone();
                    journal.records.extend(appended);
                    return Ok(self.remember_journal(VerifiedJournal {
                        head: head.clone(),
                        bytes,
                        journal,
                        tip,
                    }));
                }
            }
        }
        // Anything else, including a failed tail, gets the full verification and its exact error.
        let (journal, tip) = super::verify_journal_tip(Some(head), Some(&bytes))?;
        Ok(self.remember_journal(VerifiedJournal {
            head: head.clone(),
            bytes,
            journal,
            tip,
        }))
    }

    fn remember_journal(&self, verified: VerifiedJournal) -> Arc<VerifiedJournal> {
        let verified = Arc::new(verified);
        if let Some(cache) = &self.cache {
            let mut memo = cache.memo();
            memo.journal = Some(Arc::clone(&verified));
            memo.journal_file = None;
        }
        verified
    }

    /// Bind the SQLite marker and logical state to `record` in one read transaction. A cached
    /// state is reused only for the same file, marker and record.
    fn bind(
        &self,
        conn: &mut Connection,
        record: &Record,
    ) -> std::result::Result<StateAccumulator, Held> {
        let Some(cache) = &self.cache else {
            return super::verify_binding_state(conn, record);
        };
        let key = record_key(record);
        let before = file_id(&self.db_path).map_err(|_| Held::DatabaseError)?;
        let tx = conn.transaction().map_err(|_| Held::DatabaseError)?;
        super::check_marker(&tx, record)?;
        let mark = super::history_mark(&tx);
        let memo = cache.memo().state.clone();
        let hit = mark.and_then(|mark| {
            memo.filter(|m| m.file == before && m.record == key && m.mark == mark)
        });
        let outcome = match hit {
            Some(memo) => memo.state,
            None => {
                cache.full_scans.fetch_add(1, Ordering::Relaxed);
                let outcome = super::scan_state(&tx, record);
                let remember = !matches!(outcome, Err(Held::DatabaseError))
                    && file_id(&self.db_path).ok() == Some(before);
                if let (Some(mark), true) = (mark, remember) {
                    cache.memo().state = Some(StateMemo {
                        file: before,
                        record: key,
                        mark,
                        state: outcome.clone(),
                    });
                }
                outcome
            }
        };
        tx.commit().map_err(|_| Held::DatabaseError)?;
        outcome
    }

    /// Admit under the lock against the current independent authority.
    fn prove(&self, conn: &mut Connection) -> Result<Proved> {
        self.check_db(conn)?;
        if let Some(cache) = &self.cache {
            cache.verifications.fetch_add(1, Ordering::Relaxed);
        }
        let auth = self.read_authority()?;
        if auth.enrolling || auth.pending.is_some() {
            return Err(err("witness held"));
        }
        let journal = self.current_journal(&auth.head)?;
        let proved = (|| {
            if auth.head.journal_tip != auth.head.committed_hash {
                return Err(Held::UnresolvedTail);
            }
            let journal = journal?;
            let state = self.bind(conn, journal.tip.last())?;
            Ok(Proved {
                head: auth.head.clone(),
                journal,
                state,
            })
        })();
        let proved = proved.map_err(|e| err(format!("admission held: {e:?}")))?;
        self.check_records(&proved.head, &proved.journal)
            .map_err(|e| err(format!("admission held: {e}")))?;
        Ok(proved)
    }

    /// Hold when the replay record store proves history the settled head does not cover: a
    /// database volume restored together with its authority to an earlier checkpoint agrees
    /// with itself, but the surviving store still holds the later records. Uncached, every
    /// replica is read; through the serving cache only new names are checked, and nothing at all
    /// while the store holds only what the last listing or this process's own writes left there.
    fn check_records(
        &self,
        head: &TrustedHead,
        journal: &Arc<VerifiedJournal>,
    ) -> std::result::Result<(), String> {
        let Some(root) = &self.records else {
            return Ok(());
        };
        let Some(cache) = &self.cache else {
            return super::records::check_store(root, head, &journal.journal);
        };
        let stamp = super::records::store_stamp(root)?;
        let mut guard = cache.store.lock().unwrap_or_else(PoisonError::into_inner);
        let same = |memo: &StoreMemo| {
            Arc::ptr_eq(&memo.journal, journal) || memo.journal.bytes == journal.bytes
        };
        if let Some(memo) = guard.as_ref()
            && same(memo)
            && memo.published.is_empty()
            && memo.stamp.is_some()
            && memo.stamp == stamp
        {
            return memo.outcome.clone();
        }
        // Covered names stay covered only while the chain grows by appending.
        let reused = guard.take().and_then(|mut memo| {
            if !same(&memo) {
                let appended = appended_records(&memo.journal.bytes, &journal.bytes)?;
                memo.chain.extend(super::records::replicas(&appended));
            }
            memo.journal = Arc::clone(journal);
            Some(memo)
        });
        let mut memo = reused.unwrap_or_else(|| StoreMemo {
            journal: Arc::clone(journal),
            chain: super::records::replicas(&journal.journal.records).collect(),
            covered: HashSet::new(),
            published: Vec::new(),
            stamp: None,
            outcome: Ok(()),
        });
        // The records this process published count as covered once the verified chain holds them. One
        // the chain lacks is evidence like any other, so the listing below reads it.
        let published = std::mem::take(&mut memo.published);
        if memo.stamp.is_some()
            && memo.stamp == stamp
            && memo.outcome.is_ok()
            && published.iter().all(|name| memo.chain.contains_key(name))
        {
            memo.covered.extend(published);
            *guard = Some(memo);
            return Ok(());
        }
        cache.store_listings.fetch_add(1, Ordering::Relaxed);
        // The stamp was read before the listing, so a record published since changes it. A failed
        // read may pass, so it is not remembered: without a stamp the next proof reads again.
        let checked = super::records::check_new_records(root, head, &memo.chain, &mut memo.covered);
        let (stamp, outcome) = match checked {
            Ok(None) => (stamp, Ok(())),
            Ok(Some(reason)) => (stamp, Err(reason)),
            Err(error) => (None, Err(error)),
        };
        memo.stamp = stamp;
        memo.outcome = outcome.clone();
        *guard = Some(memo);
        outcome
    }

    /// Whether the replay record store at `deltas` already holds records of some history, which
    /// a fresh enrolment refuses (see [`USED_REPLAY_ROOT`]).
    pub fn replay_records_exist(deltas: &Path) -> Result<bool> {
        super::records::has_any(deltas).map_err(err)
    }

    /// Freshness must be attested by the provisioner: existing empty legacy databases cannot be
    /// distinguished from a newly created database by inspecting SQLite. No legacy adoption here.
    pub fn enrol_fresh(
        &mut self,
        conn: &mut Connection,
        freshly_created: bool,
    ) -> Result<TrustedHead> {
        self.check_db(conn)?;
        self.forget();
        if !freshly_created
            || has_artifacts(&self.authority, "authority.json")?
            || has_artifacts(&self.journal, "journal.json")?
        {
            return Err(err("not a fresh unprovisioned database"));
        }
        if let Some(root) = &self.records
            && super::records::has_any(root).map_err(err)?
        {
            return Err(err(USED_REPLAY_ROOT));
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
        let digest = logical_digest(&tx).map_err(err)?;
        self.publish_genesis(tx, digest)
    }

    /// Whether the current authority records an interrupted enrolment.
    pub fn enrolment_interrupted(&self) -> bool {
        self.read_authority()
            .is_ok_and(|authority| authority.enrolling)
    }

    /// Adopt an existing history only when a separate, intact baseline proves its full contents.
    pub fn enrol_existing(
        &mut self,
        conn: &mut Connection,
        baseline: &Path,
    ) -> Result<TrustedHead> {
        self.check_db(conn)?;
        self.forget();
        for root in [&self.authority, &self.journal] {
            for entry in fs::read_dir(root).map_err(err)? {
                let name = entry.map_err(err)?.file_name();
                let name = name.to_string_lossy();
                if name.starts_with("authority.")
                    || name.starts_with("journal.")
                    || name.starts_with(".authority.")
                    || name.starts_with(".journal.")
                {
                    return Err(err(
                        "prior witness evidence exists; stage and activate from a witnessed package",
                    ));
                }
            }
        }
        if let Some(root) = &self.records
            && super::records::has_any(root).map_err(err)?
        {
            return Err(err(
                "prior witness records exist; stage and activate from a witnessed package",
            ));
        }
        ensure_no_sqlite_sidecars(baseline)?;
        let meta = fs::symlink_metadata(baseline).map_err(err)?;
        let live = fs::metadata(&self.db_path).map_err(err)?;
        if !meta.is_file()
            || meta.permissions().mode() & 0o077 != 0
            || (meta.dev() == live.dev() && meta.ino() == live.ino())
        {
            return Err(err("baseline must be a separate private regular file"));
        }
        let held = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(baseline)
            .map_err(err)?;
        let opened = held.metadata().map_err(err)?;
        if (opened.dev(), opened.ino()) != (meta.dev(), meta.ino()) {
            return Err(err("baseline changed while opening"));
        }
        let absolute = fs::canonicalize(baseline).map_err(err)?;
        let encoded: String = absolute
            .as_os_str()
            .as_bytes()
            .iter()
            .map(|b| format!("%{b:02X}"))
            .collect();
        let uri = format!("file:{encoded}?immutable=1");
        let mut baseline_conn = Connection::open_with_flags(
            uri,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
                | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX
                | rusqlite::OpenFlags::SQLITE_OPEN_URI
                | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .map_err(err)?;
        let after = fs::symlink_metadata(baseline).map_err(err)?;
        if !after.is_file() || (after.dev(), after.ino()) != (opened.dev(), opened.ino()) {
            return Err(err("baseline changed while opening"));
        }
        let baseline_tx = baseline_conn.transaction().map_err(err)?;
        check_integrity(&baseline_tx)?;
        let baseline_digest = logical_digest(&baseline_tx).map_err(err)?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(err)?;
        let version: u32 = tx
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .map_err(err)?;
        if version != migrations::LATEST {
            return Err(err("schema not current"));
        }
        check_integrity(&tx)?;
        let enrolled: bool = tx
            .query_row("SELECT EXISTS(SELECT 1 FROM recovery_state)", [], |r| {
                r.get(0)
            })
            .map_err(err)?;
        if enrolled {
            return Err(err("database already enrolled"));
        }
        let has_history: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM points) OR EXISTS(SELECT 1 FROM deleted_keys) OR EXISTS(SELECT 1 FROM devices)", [], |r| r.get(0)
        ).map_err(err)?;
        if !has_history {
            return Err(err(
                "database has no history; use enrol --fresh for a new hub",
            ));
        }
        let digest = logical_digest(&tx).map_err(err)?;
        if digest != baseline_digest {
            return Err(err("baseline digest does not match database"));
        }
        self.publish_genesis(tx, digest)
    }

    fn publish_genesis(&self, tx: Transaction<'_>, digest: String) -> Result<TrustedHead> {
        let identity = crate::auth::token::new_uuid();
        let genesis = Record {
            identity: identity.clone(),
            generation: 0,
            revision: 0,
            predecessor: None,
            digest: digest.clone(),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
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
            activation: None,
        };
        // An interrupted enrolment is deliberately never auto-completed or silently retried.
        self.write_authority(&auth)?;
        self.write_journal(&Journal {
            version: 1,
            records: vec![genesis.clone()],
        })?;
        tx.execute(
            "INSERT INTO recovery_state VALUES (1,?1,0,0,?2)",
            (&head.identity, &digest),
        )
        .map_err(err)?;
        if let Some((error, _)) = fault::hit(&self.db_path, fault::Step::BeforeSqliteCommit) {
            return Err(error);
        }
        tx.commit().map_err(err)?;
        if let Some((error, _)) = fault::hit(&self.db_path, fault::Step::BeforeJournalCommit) {
            return Err(error);
        }
        sync_database_parent(&self.db_path)?;
        self.replicate(&[&genesis])?;
        auth.enrolling = false;
        self.write_authority(&auth)?;
        Ok(head)
    }

    /// Offline re-enrolment of a history enrolled under the retired version 1 logical digest.
    ///
    /// Proves the version 1 chain against the independent authority and that SQLite holds exactly
    /// its witnessed state (marker plus full version 1 digest): the settled head, or for an
    /// interrupted ordinary revision whichever of the prepare or its exact predecessor SQLite
    /// holds. Then archives the old authority and journal beside them (`authority.v1.json`,
    /// `journal.v1.json`) and enrols the same history under a new recovery identity at
    /// generation 0 and revision 0 with the version 2 digest, in the order of a fresh enrolment
    /// (an interruption is finished by `recovery settle`). Paired phones stay paired and see the
    /// new identity as a restore. Anything else is refused and changes nothing.
    pub fn reenrol_v1(&mut self, conn: &mut Connection) -> Result<TrustedHead> {
        self.check_db(conn)?;
        self.forget();
        let authority_bytes = read_private(&self.authority.join("authority.json"))?;
        let auth = self.read_authority()?;
        if auth.enrolling || auth.activation.is_some() {
            return Err(err(
                "an interrupted enrolment or activation cannot be re-enrolled",
            ));
        }
        let journal_bytes = read_private(&self.journal.join("journal.json"))?;
        // A rerun after an interruption before the new authority may find its own archives.
        for (archive, bytes) in [
            (self.authority.join(LEGACY_AUTHORITY), &authority_bytes),
            (self.journal.join(LEGACY_JOURNAL), &journal_bytes),
        ] {
            if fs::symlink_metadata(&archive).is_ok() && read_private(&archive)? != *bytes {
                return Err(err(format!(
                    "a different re-enrolment archive already exists: {}",
                    archive.display()
                )));
            }
        }
        let target = match &auth.pending {
            None => {
                let journal = verify_journal(Some(&auth.head), Some(&journal_bytes))
                    .map_err(|held| err(format!("version 1 journal held: {held:?}")))?;
                journal
                    .records
                    .last()
                    .cloned()
                    .ok_or_else(|| err("empty journal"))?
            }
            Some(prepare) => {
                let prepare_hash = record_hash(prepare);
                if !matches!(prepare.state, RecordState::Prepared)
                    || prepare.identity != auth.head.identity
                    || prepare.generation != auth.head.generation
                    || auth.head.revision.checked_add(1) != Some(prepare.revision)
                    || prepare.predecessor.as_deref() != Some(auth.head.committed_hash.as_str())
                    || prepare_hash != auth.head.journal_tip
                {
                    return Err(err("invalid independent prepare"));
                }
                let previous = TrustedHead {
                    journal_tip: auth.head.committed_hash.clone(),
                    ..auth.head.clone()
                };
                let mut journal: Journal = serde_json::from_slice(&journal_bytes).map_err(err)?;
                if let Some(position) = journal
                    .records
                    .iter()
                    .rposition(|record| record_hash(record) == prepare_hash)
                {
                    journal.records.truncate(position);
                }
                let prefix_bytes = serde_json::to_vec(&journal).map_err(err)?;
                let prefix = verify_journal(Some(&previous), Some(&prefix_bytes))
                    .map_err(|held| err(format!("version 1 journal held: {held:?}")))?;
                // The state SQLite holds decides, as settlement would: the prepare when its marker
                // is present, otherwise the exact predecessor.
                if marker_is(conn, prepare)? {
                    prepare.clone()
                } else {
                    prefix
                        .records
                        .last()
                        .cloned()
                        .ok_or_else(|| err("empty journal"))?
                }
            }
        };
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(err)?;
        super::check_marker(&tx, &target)
            .map_err(|held| err(format!("re-enrolment held: {held:?}")))?;
        if super::legacy_v1_digest(&tx).map_err(err)? != target.digest {
            return Err(err(
                "the database is not exactly the witnessed version 1 history; nothing was changed",
            ));
        }
        let digest = logical_digest(&tx).map_err(err)?;
        publish(&self.authority, LEGACY_AUTHORITY, &authority_bytes)?;
        publish(&self.journal, LEGACY_JOURNAL, &journal_bytes)?;
        let identity = crate::auth::token::new_uuid();
        let genesis = Record {
            identity: identity.clone(),
            generation: 0,
            revision: 0,
            predecessor: None,
            digest: digest.clone(),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        };
        let hash = record_hash(&genesis);
        let head = TrustedHead {
            identity,
            generation: 0,
            revision: 0,
            committed_hash: hash.clone(),
            journal_tip: hash,
        };
        let mut next = Authority {
            version: 1,
            head: head.clone(),
            pending: None,
            enrolling: true,
            activation: None,
        };
        self.write_authority(&next)?;
        self.write_journal(&Journal {
            version: 1,
            records: vec![genesis.clone()],
        })?;
        let changed = tx
            .execute(
                "UPDATE recovery_state SET identity=?1, generation=0, revision=0, digest=?2 WHERE singleton=1",
                (&head.identity, &digest),
            )
            .map_err(err)?;
        if changed != 1 {
            return Err(err("recovery marker changed"));
        }
        tx.commit().map_err(err)?;
        sync_database_parent(&self.db_path)?;
        self.replicate(&[&genesis])?;
        next.enrolling = false;
        self.write_authority(&next)?;
        Ok(head)
    }

    /// Read and admit under the lock. A held or malformed authority is never treated as new.
    pub fn read(&self, conn: &mut Connection) -> Result<TrustedHead> {
        self.prove(conn).map(|proved| proved.head)
    }

    /// Return the same journal bytes admitted against the current independent authority.
    pub fn proof(&self, conn: &mut Connection) -> Result<(TrustedHead, Vec<u8>)> {
        let proved = self.prove(conn)?;
        Ok((proved.head, proved.journal.bytes.clone()))
    }

    /// Read the current independently trusted proof without binding it to the active SQLite
    /// file. This is for offline staging when that file may be the stale copy being replaced. For
    /// a revision that was interrupted before the database was lost, the proof reaches the end that
    /// revision will have, which is returned too; the authority itself changes only when a stage
    /// built on that proof is activated ([`Witness::prepare_activation`]).
    pub fn independent_proof(&self) -> Result<(TrustedHead, Vec<u8>, Option<Settlement>)> {
        let proof = self.offline_proof(&self.read_authority()?)?;
        let settlement = proof.ending.map(|ending| ending.settlement());
        Ok((proof.head, proof.bytes, settlement))
    }

    /// Settle only the exact pending operation, checking its separately stored input delta first
    /// when the prepare represents accepted input.
    pub fn resume_pending(&mut self, conn: &mut Connection, deltas: &Path) -> Result<TrustedHead> {
        self.check_db(conn)?;
        let authority = self.read_authority()?;
        if let Some(receipt) = authority
            .pending
            .as_ref()
            .and_then(|prepare| prepare.input_receipt.as_ref())
        {
            let root = private_root(deltas)?;
            if root.starts_with(&self.authority)
                || self.authority.starts_with(&root)
                || root.starts_with(&self.journal)
                || self.journal.starts_with(&root)
            {
                return Err(err("delta root overlaps witness"));
            }
            read_delta(&root, receipt)?;
            self.resume_inner(conn, true)
        } else {
            self.resume_inner(conn, false)
        }
    }

    /// Offline in-place schema upgrade of a managed database (`trackex-hub migrate`), with the
    /// service stopped and this witness lock held. See [`Witness::migrate_with`].
    pub fn migrate_schema(&mut self, conn: &mut Connection) -> Result<Option<TrustedHead>> {
        self.migrate_with(conn, &migrations::steps())
    }

    /// Prove the journal against the independent authority and SQLite's marker and full logical
    /// digest, then apply every pending step in one SQLite transaction and publish it as one
    /// ordinary witnessed revision with a [`MigrationReceipt`], through the same prepare, commit
    /// and settle window as any other revision. Identity, generation, paired devices, invitations
    /// and the hub secret are kept. After each step the logical digest is rescanned in full and
    /// must equal the digest before it, or the digest the step's declared transform predicts;
    /// anything else returns an error before anything is published, and the rollback leaves the
    /// database at its old schema and witnessed revision. `None` when the schema is current.
    pub(crate) fn migrate_with(
        &mut self,
        conn: &mut Connection,
        steps: &[migrations::Step],
    ) -> Result<Option<TrustedHead>> {
        self.check_db(conn)?;
        self.forget();
        let target = u32::try_from(steps.len()).map_err(err)?;
        if self.read_authority()?.activation.is_some() {
            return Err(err(
                "restore activation requires `recovery resume-activation`",
            ));
        }
        let Proved {
            head,
            journal: verified,
            state,
        } = self.prove(conn)?;
        let file = file_id(&self.db_path)?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(err)?;
        let from: u32 = tx
            .pragma_query_value(None, "user_version", |row| row.get(0))
            .map_err(err)?;
        if from > target {
            return Err(err(format!(
                "database schema version {from} is newer than this build ({target})"
            )));
        }
        if from == target {
            return Ok(None);
        }
        let revision = head
            .revision
            .checked_add(1)
            .filter(|v| *v <= i64::MAX as u64)
            .ok_or_else(|| err("revision exhausted"))?;
        let predecessor_digest = verified.tip.last().digest.clone();
        let mut digest = state.digest();
        let mut transforms = Vec::new();
        for (to, step) in (1..=target).zip(steps).skip(from as usize) {
            let expected = match step.digest {
                DigestRule::Unchanged => digest.clone(),
                DigestRule::Transform(expect) => expect(&tx).map_err(err)?,
            };
            tx.execute_batch(step.sql).map_err(err)?;
            tx.pragma_update(None, "user_version", to).map_err(err)?;
            let after = logical_digest(&tx).map_err(err)?;
            if after != expected {
                return Err(err(format!(
                    "migration {to} changed the witnessed history beyond its declared digest \
                     rule; nothing was changed and the schema stays at version {from}"
                )));
            }
            if after != digest {
                transforms.push(to);
            }
            digest = after;
        }
        let next_state = state_accumulator(&tx).map_err(err)?;
        if next_state.digest() != digest {
            return Err(err("migrated digest unstable"));
        }
        let changed = tx.execute(
            "UPDATE recovery_state SET revision=?1,digest=?2 WHERE singleton=1 AND identity=?3 AND generation=?4 AND revision=?5 AND digest=?6",
            rusqlite::params![revision as i64, &digest, &head.identity, head.generation as i64, head.revision as i64, &predecessor_digest],
        ).map_err(err)?;
        if changed != 1 {
            return Err(err("predecessor marker changed"));
        }
        let mark = super::history_mark(&tx);
        let prepare = Record {
            identity: head.identity.clone(),
            generation: head.generation,
            revision,
            predecessor: Some(head.committed_hash.clone()),
            digest,
            state: RecordState::Prepared,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: Some(MigrationReceipt {
                from,
                to: target,
                transforms,
            }),
        };
        match self.publish_issued(tx, file, mark, verified, &prepare, &head, next_state) {
            Ok(settled) => Ok(Some(settled)),
            Err((error, recover)) => self
                .settle_unpublished(conn, &prepare, error, recover)
                .map(Some),
        }
    }

    /// Find an operation's settled delete or import-undo result in the currently verified journal.
    /// The returned value contains counts only; point keys and geometry remain private.
    pub fn deletion_receipt(
        &self,
        conn: &mut Connection,
        operation_id: &str,
    ) -> Result<Option<DeletionReceiptSummary>> {
        if !crate::store::points::is_run_token(operation_id) {
            return Err(err("invalid operation ID"));
        }
        let proved = self.prove(conn)?;
        let head = &proved.head;
        for record in proved.journal.journal.records.iter().filter(|record| {
            matches!(record.state, RecordState::Committed) && record.identity == head.identity
        }) {
            if let Some(receipt) = record
                .deletion_receipt
                .as_ref()
                .filter(|receipt| receipt.operation_id == operation_id)
            {
                return Ok(Some(DeletionReceiptSummary {
                    identity: record.identity.clone(),
                    operation_id: receipt.operation_id.clone(),
                    generation: record.generation,
                    revision: receipt.revision,
                    removed: receipt.removed.len(),
                    suppressed: receipt.suppressed.len(),
                    kept: 0,
                }));
            }
            if let Some(receipt) = record
                .receipt
                .as_ref()
                .filter(|receipt| receipt.operation_id == operation_id)
            {
                return Ok(Some(DeletionReceiptSummary {
                    identity: record.identity.clone(),
                    operation_id: receipt.operation_id.clone(),
                    generation: record.generation,
                    revision: receipt.revision,
                    removed: receipt.removed.len(),
                    suppressed: receipt.suppressed.len(),
                    kept: receipt.kept.len(),
                }));
            }
        }
        Ok(None)
    }

    /// Read an accepted batch's count-only receipt under the current independent proof.
    pub fn input_receipt(
        &self,
        conn: &mut Connection,
        operation_id: &str,
    ) -> Result<Option<super::InputReceiptSummary>> {
        let proved = self.prove(conn)?;
        let head = &proved.head;
        Ok(proved.journal.journal.records.iter().find_map(|record| {
            if !matches!(record.state, RecordState::Committed) || record.identity != head.identity {
                return None;
            }
            let receipt = record
                .input_receipt
                .as_ref()
                .filter(|receipt| receipt.operation_id == operation_id)?;
            Some(super::InputReceiptSummary {
                recovery_id: record.identity.clone(),
                operation_id: receipt.operation_id.clone(),
                generation: record.generation,
                revision: receipt.revision,
                received: receipt.received,
                added: receipt.added,
                dropped_deleted: receipt.dropped_deleted,
                breaks: receipt.breaks,
            })
        }))
    }

    /// Verify a sanitised staged image, reserve its next history generation independently, and
    /// write the matching prepare before the caller publishes the candidate. Keep service
    /// admission held from this call until `publish_activation` or `resume_activation` succeeds.
    pub fn prepare_activation(
        &mut self,
        conn: &mut Connection,
        staged_db: &Path,
    ) -> Result<ActivationTicket> {
        self.check_db(conn)?;
        self.forget();
        let authority = self.read_authority()?;
        if authority.enrolling {
            return Err(err("recovery authority is held"));
        }
        // Reject an unsafe stage before the cleanup below: a stage inside the journal root could
        // carry an abandoned copy's name, and a refused input must be left in place.
        let staged_meta = fs::symlink_metadata(staged_db).map_err(err)?;
        if !staged_meta.is_file() || staged_meta.permissions().mode() & 0o077 != 0 {
            return Err(err("unsafe staged database"));
        }
        let staged_path = fs::canonicalize(staged_db).map_err(err)?;
        if staged_path == self.db_path || staged_path.starts_with(&self.journal) {
            return Err(err(
                "staged database must be outside the active journal root",
            ));
        }
        let interrupted::OfflineProof {
            head: previous,
            journal,
            bytes: journal_bytes,
            ending,
        } = self
            .offline_proof(&authority)
            .map_err(|e| err(format!("recovery journal held: {e}")))?;
        // Only after the chain proves this authority current: an older one does not name the copy
        // that a later reservation, recorded in the journal, still needs.
        self.remove_abandoned_candidates(authority.activation.as_ref())?;

        let generation = previous
            .generation
            .checked_add(1)
            .filter(|value| *value <= i64::MAX as u64)
            .ok_or_else(|| err("generation exhausted"))?;
        let revision = previous
            .revision
            .checked_add(1)
            .filter(|value| *value <= i64::MAX as u64)
            .ok_or_else(|| err("revision exhausted"))?;
        let parent = self
            .db_path
            .parent()
            .ok_or_else(|| err("database has no parent"))?;
        let id = crate::auth::token::new_uuid();
        let candidate_name = format!(".trackex-activation-{id}.sqlite");
        let candidate_path = parent.join(&candidate_name);
        copy_private_file(&staged_path, &candidate_path)?;

        let result = (|| {
            let mut candidate = Connection::open(&candidate_path).map_err(err)?;
            let mode: String = candidate
                .pragma_query_value(None, "journal_mode", |row| row.get(0))
                .map_err(err)?;
            if !mode.eq_ignore_ascii_case("delete") {
                return Err(err("staged database is not a self-contained SQLite image"));
            }
            candidate
                .pragma_update(None, "synchronous", "FULL")
                .map_err(err)?;
            let version: u32 = candidate
                .pragma_query_value(None, "user_version", |row| row.get(0))
                .map_err(err)?;
            if version != crate::store::migrations::LATEST {
                return Err(err("staged database schema is not current"));
            }
            admit(&mut candidate, Some(&previous), Some(&journal_bytes))
                .map_err(|held| err(format!("staged database held: {held:?}")))?;
            verify_sanitised_stage(&candidate)?;
            let digest = logical_digest(&candidate).map_err(err)?;
            let tx = candidate
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(err)?;
            let changed = tx
                .execute(
                    "UPDATE recovery_state SET generation=?1,revision=?2 WHERE singleton=1 AND identity=?3 AND generation=?4 AND revision=?5 AND digest=?6",
                    rusqlite::params![generation as i64, revision as i64, &previous.identity, previous.generation as i64, previous.revision as i64, &digest],
                )
                .map_err(err)?;
            if changed != 1 {
                return Err(err("staged recovery marker changed"));
            }
            tx.commit().map_err(err)?;
            candidate.close().map_err(|(_, error)| err(error))?;
            sync_database_parent(&candidate_path)?;
            let candidate_hash = file_hash(&candidate_path)?;
            let prepare = Record {
                identity: previous.identity.clone(),
                generation,
                revision,
                predecessor: Some(previous.committed_hash.clone()),
                digest,
                state: RecordState::Prepared,
                receipt: None,
                deletion_receipt: None,
                input_receipt: None,
                migration_receipt: None,
            };
            // The stage holds exactly the state this ends on, so it settles the revision the lost
            // database left open before the next generation is reserved.
            if let Some(ending) = &ending {
                self.settle_ending(&journal, ending)?;
            }
            let mut held = previous.clone();
            held.journal_tip = record_hash(&prepare);
            if let Some((error, _)) = fault::hit(&self.db_path, fault::Step::BeforeReservation) {
                return Err(error);
            }
            let mut authority = self.read_authority()?;
            if authority.pending.is_some() || authority.enrolling || authority.head != previous {
                return Err(err("recovery authority changed"));
            }
            authority.head = held;
            authority.pending = Some(prepare.clone());
            authority.activation = Some(Activation {
                id: id.clone(),
                previous,
                candidate_name,
                candidate_hash,
            });
            self.write_authority(&authority)?;
            let mut pending_journal = journal;
            pending_journal.records.push(prepare.clone());
            self.write_journal(&pending_journal)?;
            self.replicate(&[&prepare])?;
            Ok(ActivationTicket { id: id.clone() })
        })();

        if result.is_err() {
            // Once authority reservation is durable, the candidate is recovery evidence and must
            // remain. Before that point no authority refers to it, so remove the private copy. An
            // authority that cannot be read may hold the reservation, so the copy stays; the next
            // activation removes it if it was abandoned.
            let unreserved = self.read_authority().is_ok_and(|authority| {
                authority
                    .activation
                    .is_none_or(|activation| activation.id != id)
            });
            if unreserved {
                let _ = fs::remove_file(candidate_path);
            }
        }
        result
    }

    /// Remove the private copies left beside the database by an activation that was killed before
    /// the authority reserved its candidate. Each holds the complete history of its stage.
    fn remove_abandoned_candidates(&self, reserved: Option<&Activation>) -> Result<()> {
        let parent = self
            .db_path
            .parent()
            .ok_or_else(|| err("database has no parent"))?;
        for entry in fs::read_dir(parent).map_err(err)? {
            let entry = entry.map_err(err)?;
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            let candidate = name.strip_suffix("-journal").unwrap_or(name);
            if !candidate.starts_with(".trackex-activation-")
                || !candidate.ends_with(".sqlite")
                || reserved.is_some_and(|activation| activation.candidate_name == candidate)
                || entry.path() == self.db_path
                || !entry.file_type().map_err(err)?.is_file()
            {
                continue;
            }
            fs::remove_file(entry.path())
                .map_err(|e| err(format!("abandoned activation copy {name}: {e}")))?;
        }
        Ok(())
    }

    /// Publish a prepared candidate after the serving connection has been drained. Consuming the
    /// connection prevents an open SQLite inode or WAL sidecar surviving the atomic replacement.
    pub fn publish_activation(
        &mut self,
        conn: Connection,
        ticket: ActivationTicket,
    ) -> Result<Connection> {
        self.check_db(&conn)?;
        let activation = self
            .read_authority()?
            .activation
            .ok_or_else(|| err("no prepared recovery activation"))?;
        if activation.id != ticket.id {
            return Err(err("activation ticket mismatch"));
        }
        self.resume_activation(conn)
    }

    /// Recover an interrupted publication. The exact reserved candidate must still exist either
    /// at the final database path or at its reserved private sibling path.
    pub fn resume_activation(&mut self, conn: Connection) -> Result<Connection> {
        self.check_db(&conn)?;
        let activation = self
            .read_authority()?
            .activation
            .ok_or_else(|| err("no pending recovery activation"))?;
        if !activation
            .candidate_name
            .starts_with(".trackex-activation-")
            || !activation.candidate_name.ends_with(".sqlite")
            || activation.candidate_name.contains('/')
            || activation.candidate_name.contains('\\')
            || !super::valid_hash(&activation.candidate_hash)
        {
            return Err(err("invalid activation image reference"));
        }
        let candidate_path = self
            .db_path
            .parent()
            .ok_or_else(|| err("database has no parent"))?
            .join(&activation.candidate_name);
        let active_hash = file_hash(&self.db_path).ok();
        if active_hash.as_deref() != Some(activation.candidate_hash.as_str()) {
            let pending_hash = file_hash(&candidate_path).ok();
            if pending_hash.as_deref() != Some(activation.candidate_hash.as_str()) {
                return Err(err(
                    "reserved staged publication is missing or changed; if the database volume \
                     was lost, stage and activate a witnessed package again",
                ));
            }
            // The journal must hold the reserved prepare before the active image is replaced:
            // a chain that cannot be rebuilt holds here, with the old database still in place.
            let prepare = self
                .read_authority()?
                .pending
                .ok_or_else(|| err("activation prepare missing"))?;
            self.activation_journal(&activation, &prepare)?;
            close_database(conn)?;
            ensure_no_sqlite_sidecars(&self.db_path)?;
            fs::rename(&candidate_path, &self.db_path).map_err(err)?;
            sync_database_parent(&self.db_path)?;
        } else {
            close_database(conn)?;
            ensure_no_sqlite_sidecars(&self.db_path)?;
        }
        let mut active = Connection::open(&self.db_path).map_err(err)?;
        if file_hash(&self.db_path)? != activation.candidate_hash {
            return Err(err("published database differs from reserved image"));
        }
        self.finish_activation(&mut active, activation)?;
        Ok(active)
    }

    fn finish_activation(&mut self, conn: &mut Connection, activation: Activation) -> Result<()> {
        self.forget();
        let mut authority = self.read_authority()?;
        let prepare = authority
            .pending
            .clone()
            .ok_or_else(|| err("activation prepare missing"))?;
        if authority.activation.as_ref().map(|a| a.id.as_str()) != Some(activation.id.as_str())
            || activation.previous.identity != prepare.identity
            || authority.head.identity != activation.previous.identity
            || authority.head.generation != activation.previous.generation
            || authority.head.revision != activation.previous.revision
            || authority.head.committed_hash != activation.previous.committed_hash
            || authority.head.journal_tip != record_hash(&prepare)
            || activation.previous.revision.checked_add(1) != Some(prepare.revision)
            || activation.previous.generation.checked_add(1) != Some(prepare.generation)
            || prepare.predecessor.as_deref() != Some(activation.previous.committed_hash.as_str())
            || !matches!(prepare.state, RecordState::Prepared)
            || record_hash(&prepare) != authority.head.journal_tip
        {
            return Err(err("invalid activation reservation"));
        }
        let (mut journal, prepare_index) = self.activation_journal(&activation, &prepare)?;
        let prefix = Journal {
            version: journal.version,
            records: journal.records[..prepare_index].to_vec(),
        };
        let prefix_bytes = serde_json::to_vec(&prefix).map_err(err)?;
        verify_journal(Some(&activation.previous), Some(&prefix_bytes))
            .map_err(|held| err(format!("activation predecessor held: {held:?}")))?;
        check_activation_tail(&journal, prepare_index, &prepare)?;
        let commit = committed(&prepare);
        if journal.records.get(prepare_index + 1).is_none() {
            journal.records.push(commit.clone());
        }
        let settled_head = settled(&commit);
        let bytes = serde_json::to_vec(&journal).map_err(err)?;
        admit(conn, Some(&settled_head), Some(&bytes))
            .map_err(|held| err(format!("published recovery image held: {held:?}")))?;
        seal_interrupted_database(conn, &self.db_path)?;
        self.write_journal(&journal)?;
        self.replicate(&[&prepare, &commit])?;
        authority.head = settled_head;
        authority.pending = None;
        authority.activation = None;
        self.write_authority(&authority)
    }

    /// The working journal holding the reserved activation `prepare`, and its index. Interrupted
    /// before the journal prepare, or with the working journal lost, the predecessor chain is
    /// rebuilt (from the replay record store where needed) and the prepare appended and
    /// published. A journal that is present but unreadable holds.
    fn activation_journal(
        &self,
        activation: &Activation,
        prepare: &Record,
    ) -> Result<(Journal, usize)> {
        let path = self.journal.join("journal.json");
        let local = match fs::symlink_metadata(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            _ => Some(self.read_journal()?),
        };
        let prepare_hash = record_hash(prepare);
        if let Some(index) = local.as_ref().and_then(|journal| {
            journal
                .records
                .iter()
                .position(|record| record_hash(record) == prepare_hash)
        }) {
            let journal = local.expect("matched above");
            // A parseable journal is trusted only once its prefix proves the reserved predecessor.
            let prefix = serde_json::to_vec(&Journal {
                version: journal.version,
                records: journal.records[..index].to_vec(),
            })
            .map_err(err)?;
            verify_journal(Some(&activation.previous), Some(&prefix))
                .map_err(|held| err(format!("activation predecessor held: {held:?}")))?;
            // Likewise its tail, which may hold only the prepare's own commit.
            check_activation_tail(&journal, index, prepare)?;
            self.check_activation_store(activation, prepare, &journal.records[..=index])?;
            return Ok((journal, index));
        }
        // Interrupted before the journal prepare: the predecessor chain may need the store.
        let mut journal = self
            .chain_to(&activation.previous, false, &[])
            .map_err(|e| err(format!("activation journal held: {e}")))?
            .0;
        journal.records.push(prepare.clone());
        self.check_activation_store(activation, prepare, &journal.records)?;
        self.write_journal(&journal)?;
        let index = journal.records.len() - 1;
        Ok((journal, index))
    }

    /// The full replay record store check for an activation: every replica must match the
    /// verified chain up to the reserved prepare (and the commit that settles it), and a record of
    /// the history's identity outside that chain is newer evidence the reservation does not
    /// cover, so it holds before the active image is replaced.
    fn check_activation_store(
        &self,
        activation: &Activation,
        prepare: &Record,
        chain: &[Record],
    ) -> Result<()> {
        let Some(root) = &self.records else {
            return Ok(());
        };
        let mut records = chain.to_vec();
        records.push(committed(prepare));
        super::records::check_store(
            root,
            &activation.previous,
            &Journal {
                version: 1,
                records,
            },
        )
        .map_err(|e| err(format!("activation journal held: {e}")))
    }

    /// Apply caller-authorised changes in one SQLite transaction. The caller must not perform
    /// transaction control or external effects inside `change`.
    pub fn issue<F>(&mut self, conn: &mut Connection, change: F) -> Result<TrustedHead>
    where
        F: FnOnce(&Transaction<'_>) -> rusqlite::Result<()>,
    {
        self.issue_with_receipt(conn, |tx, _, _| {
            change(tx).map_err(err)?;
            Ok((None, None, None))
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
            Option<super::InputReceipt>,
        )>,
    {
        let proved = self.prove(conn)?;
        self.issue_proved(conn, proved, change)
    }

    /// Issue one revision from an admission proved under this lock. The next digest is derived
    /// from the proved state plus the rows this transaction changed.
    fn issue_proved<F>(
        &mut self,
        conn: &mut Connection,
        proved: Proved,
        change: F,
    ) -> Result<TrustedHead>
    where
        F: FnOnce(
            &Transaction<'_>,
            u64,
            u64,
        ) -> Result<(
            Option<super::ImportUndoReceipt>,
            Option<super::DeletionReceipt>,
            Option<super::InputReceipt>,
        )>,
    {
        let Proved {
            head,
            journal: verified,
            state,
        } = proved;
        let file = file_id(&self.db_path)?;
        crate::store::scrub_deletes(conn).map_err(err)?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(err)?;
        let revision = head
            .revision
            .checked_add(1)
            .filter(|v| *v <= i64::MAX as u64)
            .ok_or_else(|| err("revision exhausted"))?;
        let capture = ChangeCapture::begin(&tx).map_err(err)?;
        let (receipt, deletion_receipt, input_receipt) = change(&tx, head.revision, revision)?;
        let mut next_state = state;
        capture.finish(&tx, &mut next_state).map_err(err)?;
        let digest = next_state.digest();
        // Unit tests cross-check every incremental digest against a full scan; no serving build,
        // debug or release, rescans history on a write.
        #[cfg(test)]
        {
            let full = logical_digest(&tx).map_err(err)?;
            assert_eq!(digest, full, "incremental logical digest diverged");
        }
        let predecessor_digest = &verified.tip.last().digest;
        let changed = tx.execute(
            "UPDATE recovery_state SET revision=?1,digest=?2 WHERE singleton=1 AND identity=?3 AND generation=?4 AND revision=?5 AND digest=?6",
            rusqlite::params![revision as i64, &digest, &head.identity, head.generation as i64, head.revision as i64, predecessor_digest],
        ).map_err(err)?;
        if changed != 1 {
            return Err(err("predecessor marker changed"));
        }
        // Read in the writing transaction, so it is exactly the mark this commit leaves.
        let mark = super::history_mark(&tx);
        let prepare = Record {
            identity: head.identity.clone(),
            generation: head.generation,
            revision,
            predecessor: Some(head.committed_hash.clone()),
            digest: digest.clone(),
            state: RecordState::Prepared,
            receipt,
            deletion_receipt,
            input_receipt,
            migration_receipt: None,
        };
        match self.publish_issued(tx, file, mark, verified, &prepare, &head, next_state) {
            Ok(settled) => Ok(settled),
            Err((error, recover)) => self.settle_unpublished(conn, &prepare, error, recover),
        }
    }

    /// Publish a revision prepared in `tx` and refill the cache after its durable commit.
    #[allow(clippy::too_many_arguments)]
    fn publish_issued(
        &mut self,
        tx: Transaction<'_>,
        file: (u64, u64),
        mark: Option<(i64, i64)>,
        verified: Arc<VerifiedJournal>,
        prepare: &Record,
        head: &TrustedHead,
        next_state: StateAccumulator,
    ) -> std::result::Result<TrustedHead, (Error, bool)> {
        // Nothing cached may outlive a publication that does not finish.
        self.forget();
        let mut journal = Journal {
            version: verified.journal.version,
            records: Vec::with_capacity(verified.journal.records.len() + 2),
        };
        journal.records.extend_from_slice(&verified.journal.records);
        let mut tip = verified.tip.clone();
        drop(verified);
        // The chain must accept the settled revision before anything is published: one that every
        // later proof refuses could never be taken back.
        let commit = committed(prepare);
        tip.extend(&[prepare.clone(), commit.clone()])
            .and_then(|()| tip.check_head(&settled(&commit)))
            .map_err(|held| {
                let refused = format!(
                    "the witnessed chain does not accept this revision: {held:?}; nothing was \
                     changed"
                );
                (err(refused), false)
            })?;
        let (settled, bytes) = self.publish_revision(tx, &mut journal, prepare, head)?;
        self.remember_published(file, mark, journal, bytes, tip, &settled, next_state);
        Ok(settled)
    }

    /// After a failed publication the transaction has been dropped (rolled back unless SQLite
    /// committed it). Nothing was acknowledged, so settle the pending prepare now rather than
    /// holding the hub: commit it when SQLite holds it, or abort it when SQLite still holds the
    /// exact predecessor. An aborted revision returns the original error.
    fn settle_unpublished(
        &mut self,
        conn: &mut Connection,
        prepare: &Record,
        error: Error,
        recover: bool,
    ) -> Result<TrustedHead> {
        if recover {
            let ours = self
                .read_authority()
                .ok()
                .and_then(|authority| authority.pending)
                .is_some_and(|pending| record_hash(&pending) == record_hash(prepare));
            if ours {
                // The writer published any input delta before the prepare existed.
                match self.settle_pending(conn, true) {
                    Ok(Settlement::Committed(settled)) => return Ok(settled),
                    Ok(Settlement::Aborted(_)) => {}
                    Err(settle) => {
                        return Err(err(format!("{error}; revision held: {settle}")));
                    }
                }
            }
        }
        Err(error)
    }

    /// The durable publication window of one revision. Any error leaves at most the pending
    /// authority, the journal prepare and possibly the SQLite commit; the flag says whether the
    /// caller may settle in-process (false only for an injected crash in tests).
    fn publish_revision(
        &self,
        tx: Transaction<'_>,
        journal: &mut Journal,
        prepare: &Record,
        head: &TrustedHead,
    ) -> std::result::Result<(TrustedHead, Vec<u8>), (Error, bool)> {
        let step = |step: fault::Step| fault::hit(&self.db_path, step).map_or(Ok(()), Err);
        let failed = |e: Error| (e, true);
        let mut held = head.clone();
        held.journal_tip = record_hash(prepare);
        let mut auth = Authority {
            version: 1,
            head: held,
            pending: Some(prepare.clone()),
            enrolling: false,
            activation: None,
        };
        self.write_authority(&auth).map_err(failed)?;
        step(fault::Step::BeforeJournalPrepare)?;
        journal.records.push(prepare.clone());
        self.write_journal(journal).map_err(failed)?;
        step(fault::Step::BeforeJournalReplica)?;
        self.replicate(&[prepare]).map_err(failed)?;
        step(fault::Step::BeforeSqliteCommit)?;
        let injected = step(fault::Step::SqliteCommit).err();
        if injected.is_some() {
            // With the transaction gone, the commit below fails as it would on a full disk.
            let _ = tx.execute_batch("ROLLBACK");
        }
        tx.commit()
            .map_err(|e| injected.unwrap_or_else(|| failed(err(e))))?;
        step(fault::Step::BeforeDatabaseSync)?;
        sync_database_parent(&self.db_path).map_err(failed)?;
        step(fault::Step::BeforeJournalCommit)?;
        let commit = committed(prepare);
        journal.records.push(commit.clone());
        let bytes = serde_json::to_vec(journal).map_err(|e| failed(err(e)))?;
        publish(&self.journal, "journal.json", &bytes).map_err(failed)?;
        self.replicate(&[&commit]).map_err(failed)?;
        step(fault::Step::BeforeSettledAuthority)?;
        auth.head = settled(&commit);
        auth.pending = None;
        self.write_authority(&auth).map_err(failed)?;
        Ok((auth.head, bytes))
    }

    /// Refill the cache after a durable publication. `tip` already covers the new records.
    #[allow(clippy::too_many_arguments)]
    fn remember_published(
        &self,
        file: (u64, u64),
        mark: Option<(i64, i64)>,
        journal: Journal,
        bytes: Vec<u8>,
        tip: ChainTip,
        head: &TrustedHead,
        state: StateAccumulator,
    ) {
        let Some(cache) = &self.cache else {
            return;
        };
        let Some(commit) = journal.records.last().cloned() else {
            return;
        };
        let mut memo = cache.memo();
        memo.journal = Some(Arc::new(VerifiedJournal {
            head: head.clone(),
            bytes,
            journal,
            tip,
        }));
        memo.journal_file = journal_file(&self.journal.join("journal.json"));
        // Without a mark the next proof scans in full.
        memo.state = mark.map(|mark| StateMemo {
            file,
            record: record_key(&commit),
            mark,
            state: Ok(state),
        });
    }

    /// Settle an interrupted ordinary revision at service start or admission, with the proofs of
    /// the offline commands: `settle` when SQLite holds the prepare's exact marker, `abort-prepare`
    /// when it holds the exact predecessor. Returns `None` when nothing is pending. Interrupted
    /// enrolment and restore activation are left held for their explicit offline commands.
    pub fn settle_interrupted(
        &mut self,
        conn: &mut Connection,
        deltas: &Path,
    ) -> Result<Option<Settlement>> {
        self.check_db(conn)?;
        let authority = self.read_authority()?;
        if authority.enrolling {
            return Err(err("interrupted enrolment requires `recovery settle`"));
        }
        if authority.activation.is_some() {
            return Err(err(
                "restore activation requires `recovery resume-activation`",
            ));
        }
        let Some(prepare) = authority.pending else {
            return Ok(None);
        };
        if prepare.input_receipt.is_some() && marker_is(conn, &prepare)? {
            // Committing input requires its separately stored replay evidence.
            return self
                .resume_pending(conn, deltas)
                .map(|head| Some(Settlement::Committed(head)));
        }
        self.settle_pending(conn, false).map(Some)
    }

    fn settle_pending(&mut self, conn: &mut Connection, input_checked: bool) -> Result<Settlement> {
        let prepare = self
            .read_authority()?
            .pending
            .ok_or_else(|| err("no pending revision"))?;
        if marker_is(conn, &prepare)? {
            self.resume_inner(conn, input_checked)
                .map(Settlement::Committed)
        } else {
            self.abort_prepare(conn).map(Settlement::Aborted)
        }
    }

    /// Abort the exact independently published prepare of an ordinary revision whose SQLite
    /// commit never happened. Proves the verified predecessor chain, then binds the predecessor's
    /// marker and full logical digest in SQLite, appends an abort record restating that
    /// predecessor and settles the authority on it. The operation was never acknowledged, so a
    /// same-operation-ID retry runs as a fresh operation. Anything else stays held.
    pub fn abort_prepare(&mut self, conn: &mut Connection) -> Result<TrustedHead> {
        self.check_db(conn)?;
        // Whatever follows is proved again in full: journal and state.
        self.forget();
        let mut auth = self.read_authority()?;
        if auth.enrolling || auth.activation.is_some() {
            return Err(err("only an ordinary revision prepare can be aborted"));
        }
        let prepare = auth
            .pending
            .clone()
            .ok_or_else(|| err("no pending revision"))?;
        let prepare_hash = record_hash(&prepare);
        if !matches!(prepare.state, RecordState::Prepared)
            || prepare.identity != auth.head.identity
            || prepare.generation != auth.head.generation
            || auth.head.revision.checked_add(1) != Some(prepare.revision)
            || prepare.predecessor.as_deref() != Some(auth.head.committed_hash.as_str())
            || prepare_hash != auth.head.journal_tip
        {
            return Err(err("invalid independent prepare"));
        }
        // A database volume put back from just before this revision looks like one the revision
        // never reached. Its published commit says otherwise, and no chain may leave that out.
        if self.published(&[], &committed(&prepare))? {
            return Err(err(
                "the interrupted revision was committed on a database that is no longer here; \
                 stage and activate a witnessed package",
            ));
        }
        let previous = TrustedHead {
            journal_tip: auth.head.committed_hash.clone(),
            ..auth.head.clone()
        };
        let mut journal = self.read_journal()?;
        let position = journal
            .records
            .iter()
            .rposition(|record| record_hash(record) == prepare_hash);
        let prefix_len = position.unwrap_or(journal.records.len());
        let tail = journal.records.split_off(prefix_len);
        let prefix_bytes = serde_json::to_vec(&journal).map_err(err)?;
        let prefix = verify_journal(Some(&previous), Some(&prefix_bytes))
            .map_err(|held| err(format!("abort predecessor held: {held:?}")))?;
        let base = prefix.records.last().ok_or_else(|| err("empty journal"))?;
        let abort = aborted(base, &prepare);
        // Only the prepare, or the prepare and this exact abort, may follow the predecessor.
        let abort_written = match tail.as_slice() {
            [] => false,
            [only] if record_hash(only) == prepare_hash => false,
            [first, second]
                if record_hash(first) == prepare_hash
                    && record_hash(second) == record_hash(&abort) =>
            {
                true
            }
            _ => {
                return Err(err(
                    "prepare already settled or forked; use `recovery settle`",
                ));
            }
        };
        journal.records.push(prepare);
        journal.records.push(abort.clone());
        let aborted_head = settled(&abort);
        let bytes = serde_json::to_vec(&journal).map_err(err)?;
        // Validates the whole chain and binds SQLite's marker and logical state to the predecessor.
        admit(conn, Some(&aborted_head), Some(&bytes))
            .map_err(|held| err(format!("abort held: {held:?}")))?;
        seal_interrupted_database(conn, &self.db_path)?;
        if abort_written {
            sync_journal(&self.journal)?;
        } else {
            self.write_journal(&journal)?;
        }
        self.replicate(&[&journal.records[journal.records.len() - 2], &abort])?;
        auth.head = aborted_head.clone();
        auth.pending = None;
        self.write_authority(&auth)?;
        Ok(aborted_head)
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
        let proved = self.prove(conn)?;
        match committed_operation(&proved.journal.journal.records, operation_id) {
            None => {}
            Some(Operation::Undo(receipt)) if matches_request(receipt) => {
                // A previous publication can fail after rename but before directory sync.
                File::open(&self.authority)
                    .and_then(|dir| dir.sync_all())
                    .map_err(err)?;
                return Ok(receipt.clone());
            }
            Some(_) => return Err(err(OPERATION_REUSED)),
        }
        let mut outcome = None;
        self.issue_proved(conn, proved, |tx, cutoff, revision| {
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
            Ok((Some(receipt), None, None))
        })?;
        outcome.ok_or_else(|| err("missing undo receipt"))
    }

    /// Capture accepted input under the witness lock. `backup_root` is a separately provisioned
    /// private ordinary-backup directory, not an independent authority or journal root.
    pub fn accept_input(
        &mut self,
        conn: &mut Connection,
        backup_root: &Path,
        operation_id: &str,
        batch: &[crate::store::points::NewPoint],
    ) -> Result<super::InputReceipt> {
        self.accept_input_with_gaps(conn, backup_root, operation_id, batch, &[], None)
    }

    /// [`Witness::accept_input`] submitted by the paired device `submitter`, which alone may then
    /// list the operation as its own in an authorised deletion.
    pub fn accept_input_from(
        &mut self,
        conn: &mut Connection,
        backup_root: &Path,
        operation_id: &str,
        batch: &[crate::store::points::NewPoint],
        submitter: &str,
    ) -> Result<super::InputReceipt> {
        self.accept_input_with_gaps(conn, backup_root, operation_id, batch, &[], Some(submitter))
    }

    pub(crate) fn accept_input_with_gaps(
        &mut self,
        conn: &mut Connection,
        backup_root: &Path,
        operation_id: &str,
        batch: &[crate::store::points::NewPoint],
        gaps: &[crate::api::ingest::WatchPrivacyGap],
        submitter: Option<&str>,
    ) -> Result<super::InputReceipt> {
        if !crate::store::points::is_run_token(operation_id)
            || submitter.is_some_and(|device| !crate::store::points::is_run_token(device))
            || batch.is_empty()
            || batch.len() > crate::api::ingest::MAX_FEATURES
            || batch.iter().any(|p| {
                !p.lat.is_finite()
                    || !p.lon.is_finite()
                    || !p.horizontal_accuracy.is_finite()
                    || !p.speed.is_finite()
                    || !p.course.is_finite()
                    || p.altitude.is_some_and(|v| !v.is_finite())
            })
        {
            return Err(err("invalid input request"));
        }
        let root = private_root(backup_root)?;
        if root.starts_with(&self.authority)
            || self.authority.starts_with(&root)
            || root.starts_with(&self.journal)
            || self.journal.starts_with(&root)
        {
            return Err(err("backup root overlaps witness"));
        }
        let digest = if gaps.is_empty() {
            request_digest(b"input", &serde_json::to_vec(batch).map_err(err)?)
        } else {
            request_digest(
                b"input-with-watch-gaps-v1",
                &serde_json::to_vec(&(batch, gaps)).map_err(err)?,
            )
        };
        let matches =
            |r: &super::InputReceipt| r.operation_id == operation_id && r.request_digest == digest;
        self.check_db(conn)?;
        if let Some(pending) = self.read_authority()?.pending {
            let receipt = pending
                .input_receipt
                .as_ref()
                .filter(|r| matches(r))
                .ok_or_else(|| err("different pending operation"))?;
            read_delta(&root, receipt)?;
            self.resume_inner(conn, true)?;
        }
        let proved = self.prove(conn)?;
        match committed_operation(&proved.journal.journal.records, operation_id) {
            None => {}
            Some(Operation::Input(receipt)) if matches(receipt) => {
                if !evidence::pruned(&root, &proved.head.identity, receipt)? {
                    read_delta(&root, receipt)?;
                }
                File::open(&self.authority)
                    .and_then(|d| d.sync_all())
                    .map_err(err)?;
                return Ok(receipt.clone());
            }
            Some(_) => return Err(err(OPERATION_REUSED)),
        }
        let mut outcome = None;
        self.issue_proved(conn, proved, |tx, cutoff, revision| {
            let (counts, delta) =
                crate::api::ingest::store_batch_tx(tx, batch, gaps).map_err(err)?;
            let payload = serde_json::to_vec(&delta).map_err(err)?;
            let delta_digest = delta_hash(&payload);
            // A content-addressed copy is durable before independent prepare publication.
            publish(&root, &delta_digest, &payload)?;
            let receipt = super::InputReceipt {
                operation_id: operation_id.into(),
                request_digest: digest,
                delta_digest,
                cutoff,
                revision,
                received: batch.len(),
                added: counts.added,
                dropped_deleted: counts.dropped_deleted,
                breaks: delta.flags.len(),
                submitter: submitter.map(str::to_owned),
            };
            outcome = Some(receipt.clone());
            Ok((None, None, Some(receipt)))
        })?;
        outcome.ok_or_else(|| err("missing input receipt"))
    }

    /// Capture a day deletion at the current witnessed head using a stable caller operation ID.
    /// Offline and test callers only; the managed route uses [`Witness::delete_day_authorised`].
    pub fn delete_day(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        day: &str,
    ) -> Result<super::DeletionReceipt> {
        if crate::geo::parse_date(day).is_none() {
            return Err(err("invalid day"));
        }
        let request = DeletionRequest {
            digest: request_digest(b"day", day.as_bytes()),
            legacy: None,
            authorisation: None,
        };
        self.delete_with_proof(conn, operation_id, &request, |tx, protected| {
            crate::api::delete::delete_day_tx(tx, day, protected)
        })
    }

    /// Capture a day deletion the owner authorised at `authorisation.revision`: points inserted by
    /// input revisions after it survive, except those of the listed own operations.
    pub fn delete_day_authorised(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        day: &str,
        authorisation: &DeletionAuthorisation,
    ) -> Result<super::DeletionReceipt> {
        if crate::geo::parse_date(day).is_none() {
            return Err(err("invalid day"));
        }
        let request = DeletionRequest::authorised(b"day", day.as_bytes(), authorisation);
        self.delete_with_proof(conn, operation_id, &request, |tx, protected| {
            crate::api::delete::delete_day_tx(tx, day, protected)
        })
    }

    /// Capture an area deletion at the current witnessed head without retaining its circle in the
    /// independent journal. Offline and test callers only; the managed route uses
    /// [`Witness::delete_area_authorised`].
    pub fn delete_area(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        circle: &crate::api::delete::Circle,
    ) -> Result<super::DeletionReceipt> {
        let request = DeletionRequest {
            digest: request_digest(b"area", &canonical_circle(circle)?),
            legacy: None,
            authorisation: None,
        };
        self.delete_with_proof(conn, operation_id, &request, |tx, protected| {
            crate::api::delete::delete_area_tx(tx, circle, protected)
        })
    }

    /// Capture an area deletion the owner authorised at `authorisation.revision`, with the same
    /// protection of later input as [`Witness::delete_day_authorised`].
    pub fn delete_area_authorised(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        circle: &crate::api::delete::Circle,
        authorisation: &DeletionAuthorisation,
    ) -> Result<super::DeletionReceipt> {
        let canonical = canonical_circle(circle)?;
        let request = DeletionRequest::authorised(b"area", &canonical, authorisation);
        self.delete_with_proof(conn, operation_id, &request, |tx, protected| {
            crate::api::delete::delete_area_tx(tx, circle, protected)
        })
    }

    fn delete_with_proof<F>(
        &mut self,
        conn: &mut Connection,
        operation_id: &str,
        request: &DeletionRequest<'_>,
        change: F,
    ) -> Result<super::DeletionReceipt>
    where
        F: FnOnce(
            &Transaction<'_>,
            &std::collections::BTreeSet<super::PointKey>,
        ) -> std::result::Result<
            crate::api::delete::DeleteEffects,
            crate::store::StoreError,
        >,
    {
        if !crate::store::points::is_run_token(operation_id) {
            return Err(err("invalid operation ID"));
        }
        let matches = |r: &super::DeletionReceipt| request.matches(operation_id, r);
        self.check_db(conn)?;
        if let Some(pending) = self.read_authority()?.pending {
            if !pending.deletion_receipt.as_ref().is_some_and(&matches) {
                return Err(err("different pending operation"));
            }
            self.resume(conn)?;
        }
        let proved = self.prove(conn)?;
        match committed_operation(&proved.journal.journal.records, operation_id) {
            None => {}
            Some(Operation::Deletion(receipt)) if matches(receipt) => {
                File::open(&self.authority)
                    .and_then(|dir| dir.sync_all())
                    .map_err(err)?;
                return Ok(receipt.clone());
            }
            Some(_) => return Err(err(OPERATION_REUSED)),
        }
        // Only after a same-ID retry has had its stored receipt: the authorised revision must not
        // be ahead of the head, and later input is protected from the predicate.
        let protected = match request.authorisation {
            Some(authorisation) => self.protected_since(&proved, authorisation)?,
            None => std::collections::BTreeSet::new(),
        };
        let mut outcome = None;
        self.issue_proved(conn, proved, |tx, cutoff, revision| {
            let effects = change(tx, &protected).map_err(err)?;
            let removed = effects.removed.clone();
            let suppressed = effects.suppressed.clone();
            let purged_runs = effects.purged_runs.clone();
            let flags = effects.flags();
            let receipt = super::DeletionReceipt {
                operation_id: operation_id.to_owned(),
                request_digest: request.digest.clone(),
                cutoff,
                revision,
                removed,
                suppressed,
                flags,
                purged_runs,
            };
            outcome = Some(receipt.clone());
            Ok((None, Some(receipt), None))
        })?;
        outcome.ok_or_else(|| err("missing deletion receipt"))
    }

    /// The keys inserted by committed input revisions after the authorised revision up to the
    /// proved head, read from their private input deltas, less those of the listed own operations.
    /// Refused as a changed history: an authorised revision ahead of the head or too far behind
    /// it, an authorised revision whose committed record is missing or under another identity or
    /// generation, any committed revision in the range with another identity or generation or no
    /// replay evidence, and a listed operation in the range that the deleting device did not
    /// submit (another device's batch, or one with no recorded submitter). The whole request is
    /// refused rather than the entry ignored, so the owner authorises again at the new head.
    fn protected_since(
        &self,
        proved: &Proved,
        authorisation: &DeletionAuthorisation,
    ) -> Result<std::collections::BTreeSet<super::PointKey>> {
        let head = &proved.head;
        let mut protected = std::collections::BTreeSet::new();
        if authorisation.revision > head.revision
            || head.revision - authorisation.revision > MAX_AUTHORISED_LAG
        {
            return Err(err(HISTORY_CHANGED));
        }
        if authorisation.revision == head.revision {
            return Ok(protected);
        }
        let records = &proved.journal.journal.records;
        let mut base = records.iter().filter(|record| {
            matches!(record.state, RecordState::Committed)
                && record.revision == authorisation.revision
        });
        let base_matches = base.next().is_some_and(|record| {
            record.identity == head.identity && record.generation == head.generation
        }) && base.next().is_none();
        if !base_matches {
            return Err(err(HISTORY_CHANGED));
        }
        let root = self
            .records
            .as_ref()
            .ok_or_else(|| err("input deltas unavailable"))?;
        for record in records.iter().filter(|record| {
            matches!(record.state, RecordState::Committed)
                && record.revision > authorisation.revision
        }) {
            if record.identity != head.identity || record.generation != head.generation {
                return Err(err(HISTORY_CHANGED));
            }
            if let Some(receipt) = &record.input_receipt {
                if authorisation.own_operations.contains(&receipt.operation_id) {
                    if receipt.submitter.as_deref() != Some(authorisation.submitter.as_str()) {
                        return Err(err(HISTORY_CHANGED));
                    }
                    continue;
                }
                // Without it nobody can say what the owner had not seen, so the owner looks again.
                if evidence::pruned(root, &head.identity, receipt)? {
                    return Err(err(HISTORY_CHANGED));
                }
                let delta = read_delta(root, receipt)?;
                protected.extend(delta.points.iter().map(|point| super::PointKey {
                    device_id: point.device_id.clone(),
                    ts_ms: point.ts_ms,
                    source: point.source.as_str().to_owned(),
                }));
            } else if record.deletion_receipt.is_none()
                && record.receipt.is_none()
                && record.migration_receipt.is_none()
            {
                // An activation or a generic revision carries no evidence of what it inserted.
                return Err(err(HISTORY_CHANGED));
            }
        }
        Ok(protected)
    }

    /// Finish only the exact independently published prepare with matching committed SQLite state.
    /// A predecessor alone, or a missing prepare, cannot prove whether an operation took effect.
    pub fn resume(&mut self, conn: &mut Connection) -> Result<TrustedHead> {
        self.resume_inner(conn, false)
    }

    fn resume_inner(&mut self, conn: &mut Connection, input_checked: bool) -> Result<TrustedHead> {
        self.check_db(conn)?;
        self.forget();
        let mut auth = self.read_authority()?;
        if auth.activation.is_some() {
            return Err(err("restore activation requires resume_activation"));
        }
        if !input_checked
            && auth
                .pending
                .as_ref()
                .is_some_and(|p| p.input_receipt.is_some())
        {
            return Err(err("input delta must be verified before resume"));
        }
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
            self.replicate(&[&journal.records[0]])?;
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
        self.replicate(&[&prepare, &commit])?;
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
fn delta_hash(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    hash.update(b"trackex-input-delta-v1\0");
    hash.update(bytes);
    super::hex(&hash.finalize())
}

fn copy_private_file(source: &Path, target: &Path) -> Result<()> {
    let mut input = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(source)
        .map_err(err)?;
    let metadata = input.metadata().map_err(err)?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err(err("unsafe staged database"));
    }
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(target)
        .map_err(err)?;
    if let Err(error) = std::io::copy(&mut input, &mut output) {
        let _ = fs::remove_file(target);
        return Err(err(error));
    }
    if let Err(error) = output.sync_all() {
        let _ = fs::remove_file(target);
        return Err(err(error));
    }
    Ok(())
}

fn file_hash(path: &Path) -> Result<String> {
    use sha2::{Digest, Sha256};

    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(err)?;
    let metadata = file.metadata().map_err(err)?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err(err("unsafe activation image"));
    }
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer).map_err(err)?;
        if read == 0 {
            break;
        }
        hash.update(&buffer[..read]);
    }
    Ok(hex(&hash.finalize()))
}

fn verify_sanitised_stage(conn: &Connection) -> Result<()> {
    for table in [
        "devices",
        "invitations",
        "hub_secret",
        "day_geometry",
        "day_summary",
        "day_line_boxes",
        "tiles",
    ] {
        let sql = format!("SELECT EXISTS(SELECT 1 FROM {table})");
        let found: bool = conn.query_row(&sql, [], |row| row.get(0)).map_err(err)?;
        if found {
            return Err(err(format!("staged {table} was not sanitised")));
        }
    }
    let bad_index: bool = conn
        .query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM day_index
                 WHERE generation != 1 OR point_count = 0 OR point_count !=
                     (SELECT count(*) FROM points WHERE points.day = day_index.day)
             ) OR EXISTS(
                 SELECT day FROM points GROUP BY day
                 EXCEPT SELECT day FROM day_index
             )",
            [],
            |row| row.get(0),
        )
        .map_err(err)?;
    let bad_tile_cache: bool = conn
        .query_row(
            "SELECT (SELECT count(*) FROM tile_cache_state) != 1 OR EXISTS(
                 SELECT 1 FROM tile_cache_state
                 WHERE tile_rows != 0 OR tile_bytes != 0 OR last_stored != 0
             )",
            [],
            |row| row.get(0),
        )
        .map_err(err)?;
    if bad_index || bad_tile_cache {
        return Err(err("staged recovery indexes were not rebuilt"));
    }
    Ok(())
}

fn close_database(conn: Connection) -> Result<()> {
    conn.close().map_err(|(_, error)| err(error))
}

fn ensure_no_sqlite_sidecars(path: &Path) -> Result<()> {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        match fs::symlink_metadata(Path::new(&name)) {
            Ok(_) => return Err(err("SQLite sidecar remains after closing the database")),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(err(error)),
        }
    }
    Ok(())
}

fn read_delta(
    root: &Path,
    receipt: &super::InputReceipt,
) -> Result<crate::api::ingest::InputDelta> {
    if !super::valid_hash(&receipt.delta_digest) {
        return Err(err("invalid delta digest"));
    }
    let path = root.join(&receipt.delta_digest);
    if is_missing(&path) {
        return Err(err(format!(
            "the input delta of revision {} is missing; a package taken at that revision or later \
             does not need it",
            receipt.revision
        )));
    }
    let bytes = read_private(&path)?;
    if delta_hash(&bytes) != receipt.delta_digest {
        return Err(err("delta hash mismatch"));
    }
    let delta: crate::api::ingest::InputDelta = serde_json::from_slice(&bytes).map_err(err)?;
    if delta.points.len() != receipt.added || delta.flags.len() != receipt.breaks {
        return Err(err("delta count mismatch"));
    }
    Ok(delta)
}

/// Read the delta of a receipt taken from an already verified journal chain.
pub(crate) fn read_committed_delta(
    root: &Path,
    receipt: &super::InputReceipt,
) -> Result<crate::api::ingest::InputDelta> {
    read_delta(&private_root(root)?, receipt)
}

/// Load only a delta linked to a committed receipt in an independently verified journal.
pub fn load_input_delta(
    root: &Path,
    head: &TrustedHead,
    journal: &[u8],
    operation_id: &str,
) -> Result<crate::api::ingest::InputDelta> {
    let root = private_root(root)?;
    let chain = super::verify_journal(Some(head), Some(journal))
        .map_err(|e| err(format!("held: {e:?}")))?;
    let receipt = chain
        .records
        .iter()
        .filter(|r| matches!(r.state, RecordState::Committed))
        .filter_map(|r| r.input_receipt.as_ref())
        .find(|r| r.operation_id == operation_id)
        .ok_or_else(|| err("input receipt missing"))?;
    read_delta(&root, receipt)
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

/// The error a managed write maps to 409 `operation_id_reused`.
const OPERATION_REUSED: &str = "operation ID reused";
/// The error a managed deletion maps to 409 `history_recovery_changed`.
pub const HISTORY_CHANGED: &str = "history recovery changed";
/// The most own input operations one authorised deletion may list.
pub const MAX_OWN_OPERATIONS: usize = 64;
/// How far the head may have moved past an authorised revision; beyond it the owner authorises
/// again, so one request cannot make the hub read an unbounded run of input deltas.
pub const MAX_AUTHORISED_LAG: u64 = 16_384;

/// What a managed day or area deletion was authorised against: the history revision the owner
/// saw, the paired device sending the deletion, and that device's own input operations, accepted
/// after the revision, whose points the predicate may still remove (the phone's batches queued
/// ahead of the delete).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeletionAuthorisation {
    revision: u64,
    own_operations: std::collections::BTreeSet<String>,
    /// The authenticated bearer's device; a listed operation counts only if it submitted it.
    submitter: String,
}

impl DeletionAuthorisation {
    /// Valid when the revision fits SQLite's integer range, the list has at most
    /// [`MAX_OWN_OPERATIONS`] distinct operation IDs and the submitter is a device ID token.
    pub fn new(revision: u64, own_operations: Vec<String>, submitter: &str) -> Result<Self> {
        let count = own_operations.len();
        let own: std::collections::BTreeSet<String> = own_operations.into_iter().collect();
        if revision > i64::MAX as u64
            || count > MAX_OWN_OPERATIONS
            || own.len() != count
            || !own.iter().all(|id| crate::store::points::is_run_token(id))
            || !crate::store::points::is_run_token(submitter)
        {
            return Err(err("invalid deletion authorisation"));
        }
        Ok(Self {
            revision,
            own_operations: own,
            submitter: submitter.to_owned(),
        })
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The revision, then each listed operation ID in order with a length prefix.
    fn canonical(&self) -> Vec<u8> {
        let mut bytes = self.revision.to_be_bytes().to_vec();
        for id in &self.own_operations {
            bytes.push(u8::try_from(id.len()).unwrap_or(u8::MAX));
            bytes.extend_from_slice(id.as_bytes());
        }
        bytes
    }
}

/// The request a deletion receipt is matched against.
struct DeletionRequest<'a> {
    digest: String,
    /// A receipt written before the authorisation was bound into the digest: the bare predicate
    /// digest at exactly the authorised revision, with no own operations listed.
    legacy: Option<(String, u64)>,
    authorisation: Option<&'a DeletionAuthorisation>,
}

impl<'a> DeletionRequest<'a> {
    fn authorised(kind: &[u8], predicate: &[u8], authorisation: &'a DeletionAuthorisation) -> Self {
        let mut request = predicate.to_vec();
        request.push(0);
        request.extend_from_slice(&authorisation.canonical());
        let mut authorised_kind = kind.to_vec();
        authorised_kind.extend_from_slice(b"-authorised-v1");
        Self {
            digest: request_digest(&authorised_kind, &request),
            legacy: authorisation
                .own_operations
                .is_empty()
                .then(|| (request_digest(kind, predicate), authorisation.revision)),
            authorisation: Some(authorisation),
        }
    }

    fn matches(&self, operation_id: &str, receipt: &super::DeletionReceipt) -> bool {
        receipt.operation_id == operation_id
            && (receipt.request_digest == self.digest
                || self.legacy.as_ref().is_some_and(|(digest, cutoff)| {
                    receipt.request_digest == *digest && receipt.cutoff == *cutoff
                }))
    }
}

fn canonical_circle(circle: &crate::api::delete::Circle) -> Result<Vec<u8>> {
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
    Ok(canonical)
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
        input_receipt: p.input_receipt.clone(),
        migration_receipt: p.migration_receipt.clone(),
    }
}
/// The record that ends `prepare` without effect: it restates the settled record `base` before it.
fn aborted(base: &Record, prepare: &Record) -> Record {
    Record {
        identity: base.identity.clone(),
        generation: base.generation,
        revision: base.revision,
        predecessor: Some(record_hash(prepare)),
        digest: base.digest.clone(),
        state: RecordState::Aborted,
        receipt: None,
        deletion_receipt: None,
        input_receipt: None,
        migration_receipt: None,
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
/// The lock a serving managed hub holds on its own authority root for as long as it serves (the
/// witness lock is taken per request, so it cannot show which authority a hub uses). The
/// operator's `revoke` finds it held there, or refuses: a copy of the authority proves the
/// database as well as the original, but a copy cannot hold the lock the hub holds.
#[derive(Debug)]
pub struct ServingLock {
    _file: File,
}

const SERVING_LOCK: &str = "serving.lock";

fn serving_file(authority: &Path, create: bool) -> Result<Option<File>> {
    let root = private_root(authority)?;
    match OpenOptions::new()
        .read(true)
        .write(true)
        .create(create)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(root.join(SERVING_LOCK))
    {
        Ok(file) => {
            if !file.metadata().map_err(err)?.is_file()
                || file.metadata().map_err(err)?.permissions().mode() & 0o077 != 0
            {
                return Err(err("unsafe serving lock"));
            }
            Ok(Some(file))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(err(e)),
    }
}

/// Take the serving lock of `authority`; an error when another process holds it.
pub fn hold_serving(authority: &Path) -> Result<ServingLock> {
    let file = serving_file(authority, true)?.ok_or_else(|| err("serving lock missing"))?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(err("another hub is serving this authority"));
    }
    Ok(ServingLock { _file: file })
}

/// Whether another process holds the serving lock of `authority`. Creates nothing: a root that
/// never had a serving hub (or a copy of one) has no lock to find held.
pub fn serving_held(authority: &Path) -> Result<bool> {
    let Some(file) = serving_file(authority, false)? else {
        return Ok(false);
    };
    Ok(unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH | libc::LOCK_NB) } != 0)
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

/// Whether SQLite's recovery marker is exactly the one `record` binds.
fn marker_is(conn: &Connection, record: &Record) -> Result<bool> {
    let marker: Option<(String, i64, i64, String)> = conn
        .query_row(
            "SELECT identity, generation, revision, digest FROM recovery_state WHERE singleton = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()
        .map_err(err)?;
    Ok(
        marker.is_some_and(|(identity, generation, revision, digest)| {
            identity == record.identity
                && u64::try_from(generation).ok() == Some(record.generation)
                && u64::try_from(revision).ok() == Some(record.revision)
                && digest == record.digest
        }),
    )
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
fn is_missing(path: &Path) -> bool {
    matches!(fs::symlink_metadata(path), Err(e) if e.kind() == std::io::ErrorKind::NotFound)
}
/// The mark of the private regular file at `path`, if there is one.
fn journal_file(path: &Path) -> Option<FileMark> {
    fs::symlink_metadata(path)
        .ok()
        .filter(|meta| meta.is_file() && meta.permissions().mode() & 0o077 == 0)
        .map(|meta| FileMark::of(&meta))
}
pub(super) fn read_private(path: &Path) -> Result<Vec<u8>> {
    read_marked(path).map(|(bytes, _)| bytes)
}
/// [`read_private`] with the file's mark from before the read, so a change during it shows.
fn read_marked(path: &Path) -> Result<(Vec<u8>, FileMark)> {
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
    Ok((bytes, FileMark::of(&meta)))
}
/// Lets a caller that stopped waiting for a write (it timed out) stop that write from landing
/// later, once its slow fsync returns. The write checks it under its lock, just before the
/// rename; [`Abandon::set`] takes the same lock, so a write is either wholly abandoned or
/// already visible.
#[derive(Clone, Debug, Default)]
pub struct Abandon(Arc<std::sync::Mutex<bool>>);

impl Abandon {
    /// Stop the write if it has not been renamed into place yet.
    pub fn set(&self) {
        *self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = true;
    }
}

pub(super) fn publish(root: &Path, name: &str, bytes: &[u8]) -> Result<()> {
    publish_unless(root, name, bytes, None)
}

/// [`publish`] that gives up, leaving `name` as it was, when `abandon` was set before the rename.
pub(super) fn publish_unless(
    root: &Path,
    name: &str,
    bytes: &[u8],
    abandon: Option<&Abandon>,
) -> Result<()> {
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
        let gate = abandon.map(|a| {
            a.0.lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
        });
        if gate.as_deref().copied().unwrap_or(false) {
            return Err(err("the write was abandoned"));
        }
        fs::rename(&temp, root.join(name)).map_err(err)?;
        drop(gate);
        File::open(root).and_then(|d| d.sync_all()).map_err(err)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

/// The working journal after the reserved activation `prepare` may hold only that prepare's own
/// commit. Checked before the active image is replaced, not after.
fn check_activation_tail(journal: &Journal, prepare_index: usize, prepare: &Record) -> Result<()> {
    let commit = committed(prepare);
    let tail = &journal.records[prepare_index + 1..];
    if tail.iter().any(|record| {
        record.revision >= prepare.revision && record_hash(record) != record_hash(&commit)
    }) {
        return Err(err("unexpected records after activation prepare"));
    }
    if tail
        .first()
        .is_some_and(|record| record_hash(record) != record_hash(&commit))
    {
        return Err(err("activation journal tail mismatch"));
    }
    Ok(())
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

fn check_integrity(conn: &Connection) -> Result<()> {
    let mut stmt = conn.prepare("PRAGMA integrity_check").map_err(err)?;
    let rows = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(err)?;
    let checks = rows.collect::<rusqlite::Result<Vec<_>>>().map_err(err)?;
    if checks.len() != 1 || checks[0] != "ok" {
        return Err(err("database integrity check failed"));
    }
    Ok(())
}

#[cfg(test)]
mod enrol_crash_tests {
    use super::*;
    use crate::store::Store;
    use std::os::unix::fs::DirBuilderExt;

    #[test]
    fn settle_interrupted_existing_enrolment_before_and_after_commit() {
        for step in [
            fault::Step::BeforeSqliteCommit,
            fault::Step::BeforeJournalCommit,
        ] {
            let root = std::env::temp_dir().join(format!(
                "trackex-enrol-crash-{}",
                crate::auth::token::new_uuid()
            ));
            fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
            let authority = root.join("authority");
            let journal = root.join("journal");
            let deltas = root.join("deltas");
            for dir in [&authority, &journal, &deltas] {
                fs::DirBuilder::new().mode(0o700).create(dir).unwrap();
            }
            let db = journal.join("hub.sqlite");
            let baseline = root.join("baseline.sqlite");
            let mut store = Store::open(&db).unwrap();
            store
                .conn()
                .execute("INSERT INTO deleted_keys VALUES ('phone', 3, 'phone')", [])
                .unwrap();
            store
                .conn()
                .execute("VACUUM INTO ?1", [baseline.to_str().unwrap()])
                .unwrap();
            fs::set_permissions(&baseline, fs::Permissions::from_mode(0o600)).unwrap();
            let mut witness = Witness::lock(&authority, &journal, store.conn())
                .unwrap()
                .with_records(&deltas)
                .unwrap();
            fault::arm(&db, step, fault::Mode::Crash);
            assert!(
                witness
                    .enrol_existing(store.conn_mut(), &baseline)
                    .unwrap_err()
                    .to_string()
                    .contains("injected Crash")
            );
            let result = witness.resume_pending(store.conn_mut(), &deltas);
            if step == fault::Step::BeforeSqliteCommit {
                assert!(result.unwrap_err().to_string().contains("enrolment held"));
                assert!(
                    !store
                        .conn()
                        .query_row("SELECT EXISTS(SELECT 1 FROM recovery_state)", [], |r| r
                            .get::<_, bool>(0))
                        .unwrap()
                );
            } else {
                result.unwrap();
                witness.read(store.conn_mut()).unwrap();
            }
            drop(witness);
            drop(store);
            fs::remove_dir_all(root).unwrap();
        }
    }
}
