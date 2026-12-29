//! Content-addressed replica of the replay journal, kept in the deltas root.
//!
//! The active journal lives beside the database, so a provider or filesystem snapshot restore of
//! that volume rolls it back together with the database. Every record the writer appends to the
//! journal is also published here, write-once and fsynced, under `records/<record hash>` in the
//! deltas root, which is outside the database's rollback domain. The writer publishes each record
//! before the independent authority can settle on it, so every settled head has its chain here.
//!
//! [`chain_to_head`] rebuilds the chain for a trusted head by walking back from the head through
//! each record's predecessor until it meets a record of the local (possibly rolled back) journal or
//! genesis, then verifies the whole result against the head. A missing, unreadable or mismatched
//! record holds, and so does a local journal that extends beyond or beside the head: its extra
//! records are never dropped. [`check_store`] verifies every replica against its name and the
//! verified chain, and holds when the store has a record of the head's identity that the chain
//! does not contain, which means the authority itself is behind published history.

use super::{Journal, Record, TrustedHead, record_hash, valid_hash, verify_journal};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

/// Subdirectory of the deltas root that holds the records.
pub const RECORDS: &str = "records";

type Result<T> = std::result::Result<T, String>;

fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn record_bytes(record: &Record) -> Result<Vec<u8>> {
    serde_json::to_vec(record).map_err(err)
}

/// The private records directory under `deltas`, created when `create` is set.
fn records_dir(deltas: &Path, create: bool) -> Result<Option<PathBuf>> {
    let dir = deltas.join(RECORDS);
    match fs::symlink_metadata(&dir) {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            if !create {
                return Ok(None);
            }
            match fs::DirBuilder::new().mode(0o700).create(&dir) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(err(e)),
            }
            File::open(deltas).and_then(|d| d.sync_all()).map_err(err)?;
        }
        Err(e) => return Err(err(e)),
    }
    let metadata = fs::symlink_metadata(&dir).map_err(err)?;
    if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
        return Err("replay record store is not a private directory".into());
    }
    Ok(Some(dir))
}

/// Any surviving entry is evidence that the record store was previously used.
pub(super) fn has_any(deltas: &Path) -> Result<bool> {
    match records_dir(deltas, false)? {
        Some(dir) => Ok(fs::read_dir(dir)
            .map_err(err)?
            .next()
            .transpose()
            .map_err(err)?
            .is_some()),
        None => Ok(false),
    }
}

fn read_file(path: &Path) -> std::io::Result<Vec<u8>> {
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err(std::io::Error::other("unsafe replay record"));
    }
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// Read the record named `hash`; its content must hash to its name.
fn read_record(dir: &Path, hash: &str) -> Result<Record> {
    if !valid_hash(hash) {
        return Err("invalid replay record name".into());
    }
    let bytes = read_file(&dir.join(hash)).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            format!("replay record {hash} is missing")
        } else {
            format!("replay record {hash} is unreadable: {e}")
        }
    })?;
    let record: Record =
        serde_json::from_slice(&bytes).map_err(|_| format!("replay record {hash} is malformed"))?;
    if record_hash(&record) != hash {
        return Err(format!("replay record {hash} does not match its name"));
    }
    Ok(record)
}

/// The published record named `hash`, or `None` when the store does not hold it.
pub(crate) fn find(deltas: Option<&Path>, hash: &str) -> Result<Option<Record>> {
    let Some(deltas) = deltas else {
        return Ok(None);
    };
    let Some(dir) = records_dir(deltas, false)? else {
        return Ok(None);
    };
    match fs::symlink_metadata(dir.join(hash)) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        _ => read_record(&dir, hash).map(Some),
    }
}

/// How many records of the verified `chain` the store does not hold.
pub(crate) fn missing(deltas: &Path, chain: &Journal) -> Result<usize> {
    let Some(dir) = records_dir(deltas, false)? else {
        return Ok(chain.records.len());
    };
    let names = names(&dir)?;
    Ok(chain
        .records
        .iter()
        .filter(|record| !names.contains(&record_hash(record)))
        .count())
}

/// The names in `dir`, from one listing.
pub(super) fn names(dir: &Path) -> Result<HashSet<String>> {
    let mut names = HashSet::new();
    for entry in fs::read_dir(dir).map_err(err)? {
        if let Ok(name) = entry.map_err(err)?.file_name().into_string() {
            names.insert(name);
        }
    }
    Ok(names)
}

/// The store's stamp just before a publication renewed it, and the stamp it left.
pub(crate) struct Renewal {
    pub(crate) before: Option<Stamp>,
    pub(crate) after: Stamp,
}

/// Publish `records` write-once under the deltas root. An existing record must hold exactly the
/// same content; anything else holds the writer. Each new file and the directory are fsynced
/// before this returns.
pub(crate) fn publish(deltas: &Path, records: &[&Record]) -> Result<Option<Renewal>> {
    let dir = records_dir(deltas, true)?.ok_or("replay record store missing")?;
    // A record already in place counts as well as one added: an earlier attempt may have landed it
    // and failed to renew the stamp, so this retry renews it rather than leave the old stamp
    // standing over a record no serving cache has read.
    let mut renew = false;
    for record in records {
        let hash = record_hash(record);
        let bytes = record_bytes(record)?;
        let target = dir.join(&hash);
        match read_file(&target) {
            Ok(existing) if existing == bytes => {
                // A crash may have left the link without a synced directory entry.
                File::open(&target)
                    .and_then(|f| f.sync_all())
                    .map_err(err)?;
                renew = true;
                continue;
            }
            Ok(_) => return Err(format!("replay record {hash} conflicts with its name")),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(err(e)),
        }
        let temp = dir.join(format!(".{hash}-{}", crate::auth::token::new_uuid()));
        let result = (|| {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&temp)
                .map_err(err)?;
            file.write_all(&bytes).map_err(err)?;
            file.sync_all().map_err(err)?;
            // A hard link never replaces an existing name, so a record is written once.
            match fs::hard_link(&temp, &target) {
                Ok(()) => Ok(()),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                    if read_file(&target).map_err(err)? == bytes {
                        Ok(())
                    } else {
                        Err(format!("replay record {hash} conflicts with its name"))
                    }
                }
                Err(e) => Err(err(e)),
            }
        })();
        let _ = fs::remove_file(&temp);
        result?;
        renew = true;
    }
    let mut renewal = None;
    if renew {
        // Read as late as possible, so a change made here by anything else shows as another stamp.
        // One that cannot be read counts as none, which no serving cache takes over.
        let before = read_stamp(&dir).ok().flatten();
        let after = renew_stamp(&dir)?;
        renewal = Some(Renewal { before, after });
    }
    File::open(&dir).and_then(|d| d.sync_all()).map_err(err)?;
    Ok(renewal)
}

/// Publish every record of an already verified journal that the store does not hold yet, and
/// return how many that was. It succeeds only once the publication steps have completed.
pub(crate) fn backfill(deltas: &Path, journal: &Journal) -> Result<usize> {
    let dir = records_dir(deltas, true)?.ok_or("replay record store missing")?;
    let missing: Vec<&Record> = journal
        .records
        .iter()
        .filter(|record| fs::symlink_metadata(dir.join(record_hash(record))).is_err())
        .collect();
    let added = missing.len();
    // Nothing missing does not mean finished: an earlier attempt may have landed its last record
    // and then failed to renew the stamp or sync the directory. Publishing the tip again does both,
    // and the directory sync covers every entry. Each record was synced before it was linked.
    let pending = if missing.is_empty() {
        journal.records.last().into_iter().collect()
    } else {
        missing
    };
    publish(deltas, &pending)?;
    Ok(added)
}

/// The journal bytes that prove `head`: the local journal when it verifies on its own, otherwise
/// the local journal's prefix extended by published records up to the head. `ending` holds records
/// that may not be published yet: an interrupted prepare and the record that ends it. The result
/// is always fully verified against `head`.
pub(crate) fn chain_to_head(
    deltas: Option<&Path>,
    local: Option<&[u8]>,
    ending: &[Record],
    head: &TrustedHead,
) -> Result<(Journal, Vec<u8>)> {
    if let Some(bytes) = local
        && let Ok(journal) = verify_journal(Some(head), Some(bytes))
    {
        return Ok((journal, bytes.to_vec()));
    }
    let dir = match deltas {
        Some(deltas) => records_dir(deltas, false)?,
        None if ending.is_empty() => {
            let held = verify_journal(Some(head), local).err();
            return Err(format!("independent journal held: {held:?}"));
        }
        None => None,
    };
    // Without a local journal the store must reach genesis. One that does not parse holds: it
    // may record history the authority lacks, and discarding it would be a silent truncation. One
    // with no records has lost even its genesis, so it holds too and never counts as missing.
    let prefix: Vec<Record> = match local {
        None => Vec::new(),
        Some(bytes) => serde_json::from_slice::<Journal>(bytes)
            .ok()
            .filter(|journal| journal.version == 1 && !journal.records.is_empty())
            .map(|journal| journal.records)
            .ok_or("the local replay journal is malformed; recovery is held")?,
    };
    let index: HashMap<String, usize> = prefix
        .iter()
        .enumerate()
        .map(|(i, record)| (record_hash(record), i))
        .collect();
    let mut tail = Vec::new();
    let mut seen = HashSet::new();
    let mut next = Some(head.committed_hash.clone());
    let keep = loop {
        let Some(hash) = next else {
            break 0;
        };
        if let Some(&i) = index.get(&hash) {
            break i + 1;
        }
        if !seen.insert(hash.clone()) {
            return Err("replay record chain loops".into());
        }
        let record = match ending.iter().find(|record| record_hash(record) == hash) {
            Some(record) => record.clone(),
            None => {
                let dir = dir
                    .as_ref()
                    .ok_or_else(|| format!("replay record {hash} is missing"))?;
                read_record(dir, &hash)?
            }
        };
        next = record.predecessor.clone();
        tail.push(record);
    };
    tail.reverse();
    // The local journal records history beyond (or beside) the head. Every caller passes a settled
    // head, or for an interrupted revision the head that ends it, so no extra record is one the
    // abort path covers: dropping them could bring settled deletions back. Hold instead.
    if keep < prefix.len() {
        let last = &prefix[prefix.len() - 1];
        return Err(format!(
            "the local replay journal records history beyond the authority head: it reaches \
             revision {} (generation {}) but the authority head is revision {} (generation {}); \
             the authority or replay record store is older than the journal; restore both to at \
             least the journal's revision before recovery",
            last.revision, last.generation, head.revision, head.generation
        ));
    }
    let mut records = prefix;
    records.extend(tail);
    let bytes = serde_json::to_vec(&Journal {
        version: 1,
        records,
    })
    .map_err(err)?;
    let journal = verify_journal(Some(head), Some(&bytes))
        .map_err(|held| format!("rebuilt journal held: {held:?}"))?;
    Ok((journal, bytes))
}

/// The store's content stamp: a random value [`publish`] rewrites after every record it adds.
/// It never depends on a clock, so a backward clock step or a coarse timestamp cannot make a
/// changed store look unchanged, and a store restored in place brings back the stamp of the
/// records it restores. `None` when the store or its stamp is absent (a store written before the
/// stamp existed), which a serving cache never reuses.
pub(crate) type Stamp = String;

/// Name of the stamp file in the records directory (dot files are not records).
const STAMP: &str = ".stamp";

pub(crate) fn store_stamp(deltas: &Path) -> Result<Option<Stamp>> {
    let Some(dir) = records_dir(deltas, false)? else {
        return Ok(None);
    };
    read_stamp(&dir)
}

fn read_stamp(dir: &Path) -> Result<Option<Stamp>> {
    match read_file(&dir.join(STAMP)) {
        Ok(bytes) => Ok(String::from_utf8(bytes).ok().filter(|s| !s.is_empty())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(err(e)),
    }
}

/// Replace the stamp with a fresh random value, written and fsynced before it is renamed in.
fn renew_stamp(dir: &Path) -> Result<Stamp> {
    let value = crate::auth::token::new_uuid();
    let temp = dir.join(format!("{STAMP}-{value}"));
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&temp)
            .map_err(err)?;
        file.write_all(value.as_bytes()).map_err(err)?;
        file.sync_all().map_err(err)?;
        fs::rename(&temp, dir.join(STAMP)).map_err(err)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result.map(|()| value)
}

/// The name and exact size of the replica of each of `records`.
pub(crate) fn replicas(records: &[Record]) -> impl Iterator<Item = (String, u64)> + '_ {
    records.iter().map(|record| {
        let size = record_bytes(record).map_or(0, |bytes| bytes.len() as u64);
        (record_hash(record), size)
    })
}

/// A replica of a record the verified chain already holds adds no evidence, so a serving proof does
/// not read it: it must be a private file of the exact size. An offline command reads it in full.
fn check_replica(dir: &Path, name: &str, size: u64) -> Result<()> {
    let metadata = fs::symlink_metadata(dir.join(name)).map_err(err)?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err(format!("replay record {name} is unreadable: not private"));
    }
    if metadata.len() != size {
        return Err(format!("replay record {name} does not match its name"));
    }
    Ok(())
}

/// [`check_store`] for a serving cache: looks only at the names not yet in `covered` and gives the
/// reason to hold on one of the head's identity that `chain` (the verified chain's record hashes,
/// each with the size of its replica) lacks. A name the chain lacks is read and must hash to its
/// content. Names that pass are added to `covered`. An error means the store could not be read in
/// full, which may pass, so the caller must not remember it.
pub(crate) fn check_new_records(
    deltas: &Path,
    head: &TrustedHead,
    chain: &HashMap<String, u64>,
    covered: &mut HashSet<String>,
) -> Result<Option<String>> {
    let Some(dir) = records_dir(deltas, false)? else {
        return Ok(None);
    };
    for entry in fs::read_dir(&dir).map_err(err)? {
        let name = entry.map_err(err)?.file_name();
        let Some(name) = name.to_str() else {
            return Err("unexpected file in the replay record store".into());
        };
        if name.starts_with('.') || covered.contains(name) {
            continue;
        }
        if let Some(&size) = chain.get(name) {
            check_replica(&dir, name, size)?;
            covered.insert(name.to_owned());
            continue;
        }
        let record = read_record(&dir, name)?;
        if record.identity == head.identity {
            return Ok(Some(format!(
                "replay record at revision {} is beyond or beside the authority head at revision {}",
                record.revision, head.revision
            )));
        }
        covered.insert(name.to_owned());
    }
    Ok(None)
}

/// Hold when the store holds a malformed or tampered record (every replica is read and must hash
/// to its name and equal the chain's record of that name), or a record of the head's identity
/// that the verified `chain` does not contain: published history the trusted head does not cover.
pub(crate) fn check_store(deltas: &Path, head: &TrustedHead, chain: &Journal) -> Result<()> {
    let Some(dir) = records_dir(deltas, false)? else {
        return Ok(());
    };
    let chained: HashMap<String, &Record> = chain
        .records
        .iter()
        .map(|record| (record_hash(record), record))
        .collect();
    for entry in fs::read_dir(&dir).map_err(err)? {
        let name = entry.map_err(err)?.file_name();
        let Some(name) = name.to_str() else {
            return Err("unexpected file in the replay record store".into());
        };
        if name.starts_with('.') {
            continue;
        }
        // Every replica must hash to its name, including those the local journal already covers.
        let record = read_record(&dir, name)?;
        if let Some(chained) = chained.get(name) {
            if record_bytes(&record)? != record_bytes(chained)? {
                return Err(format!(
                    "replay record {name} does not match its name in the verified chain"
                ));
            }
            continue;
        }
        if record.identity == head.identity {
            return Err(format!(
                "replay record at revision {} is beyond or beside the authority head at revision {}",
                record.revision, head.revision
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::recovery::RecordState;

    fn record(revision: u64) -> Record {
        Record {
            identity: "identity-synthetic".into(),
            generation: 0,
            revision,
            predecessor: None,
            digest: format!("{revision:064x}"),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        }
    }

    fn deltas() -> PathBuf {
        let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
            "trackex-records-{}",
            crate::auth::token::new_uuid()
        ));
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        dir
    }

    /// Only a missing journal is rebuilt from the store alone. One that is present but holds no
    /// records is malformed, and may have held history the authority and the store both lack.
    #[test]
    fn a_present_journal_without_records_holds_instead_of_counting_as_missing() {
        let deltas = deltas();
        let genesis = record(0);
        publish(&deltas, &[&genesis]).unwrap();
        let hash = record_hash(&genesis);
        let head = TrustedHead {
            identity: genesis.identity.clone(),
            generation: 0,
            revision: 0,
            committed_hash: hash.clone(),
            journal_tip: hash,
        };

        // The control: the store alone proves this head when the journal is missing.
        let (rebuilt, _) = chain_to_head(Some(&deltas), None, &[], &head).unwrap();
        assert_eq!(rebuilt.records.len(), 1);

        let empty = serde_json::to_vec(&Journal {
            version: 1,
            records: Vec::new(),
        })
        .unwrap();
        let error = chain_to_head(Some(&deltas), Some(&empty), &[], &head).unwrap_err();
        assert!(error.contains("malformed"), "{error}");
        fs::remove_dir_all(&deltas).unwrap();
    }

    /// A renewal that failed after the record landed must not leave the old stamp in place when
    /// the writer retries: the retry finds the record already published, but a serving cache
    /// that saw the old stamp has not read it.
    #[test]
    fn a_retry_after_a_failed_stamp_renewal_renews_the_stamp() {
        let deltas = deltas();
        let (first, second) = (record(1), record(2));
        publish(&deltas, &[&first]).unwrap();
        let old = store_stamp(&deltas).unwrap().unwrap();
        let stamp = deltas.join(RECORDS).join(STAMP);

        // The renewal fails: a directory stands where the stamp file is renamed to.
        fs::remove_file(&stamp).unwrap();
        fs::create_dir(&stamp).unwrap();
        fs::write(stamp.join("keep"), b"x").unwrap();
        assert!(publish(&deltas, &[&second]).is_err());
        assert!(deltas.join(RECORDS).join(record_hash(&second)).exists());

        // The fault clears with the old stamp still in place; the writer retries.
        fs::remove_dir_all(&stamp).unwrap();
        fs::write(&stamp, &old).unwrap();
        fs::set_permissions(&stamp, fs::Permissions::from_mode(0o600)).unwrap();
        publish(&deltas, &[&second]).unwrap();
        assert_ne!(store_stamp(&deltas).unwrap().unwrap(), old);
        fs::remove_dir_all(&deltas).unwrap();
    }
}
