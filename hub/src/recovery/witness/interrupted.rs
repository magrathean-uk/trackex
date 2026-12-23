//! How a revision or restore activation ends when the database volume was lost before it settled.
//!
//! The authority holds the exact prepare, but the database that would show whether it took effect is
//! gone. Its caller was never answered, so either end is honest, provided every later proof agrees on
//! it. A revision whose effects are recorded outside the database is committed: a stage replays them
//! and must reach the digest the prepare recorded, and the client that asks again gets its receipt.
//! One without such a record is aborted. A reserved restore changes no history, so its generation is
//! committed without ever having been served and the next restore takes the one after it: a
//! generation is never used twice.
//!
//! The end is derived from durable files alone, so staging and activation reach the same one, also
//! after an interruption. Staging changes nothing. Activation settles the authority once the staged
//! image proved to be exactly the state the revision ends on.

use super::{
    Activation, Authority, Result, Settlement, Witness, aborted, committed, err, file_hash,
    is_missing, settled,
};
use crate::recovery::{Journal, Record, RecordState, TrustedHead, record_hash, records};

/// A verified chain for offline staging, and the end it assumes for an interrupted revision.
pub(super) struct OfflineProof {
    pub(super) head: TrustedHead,
    pub(super) journal: Journal,
    pub(super) bytes: Vec<u8>,
    pub(super) ending: Option<Ending>,
}

pub(super) struct Ending {
    prepare: Record,
    /// The commit or abort of `prepare`.
    end: Record,
}

impl Ending {
    pub(super) fn settlement(&self) -> Settlement {
        let head = settled(&self.end);
        if matches!(self.end.state, RecordState::Aborted) {
            Settlement::Aborted(head)
        } else {
            Settlement::Committed(head)
        }
    }
}

impl Witness {
    /// The chain that proves the authority's settled head, or the head its interrupted revision
    /// ends on.
    pub(super) fn offline_proof(&self, authority: &Authority) -> Result<OfflineProof> {
        if authority.enrolling {
            return Err(err("independent recovery proof is held"));
        }
        let ending = match &authority.pending {
            Some(prepare) => Some(Ending {
                prepare: prepare.clone(),
                end: self.end_of(authority, prepare)?,
            }),
            None if authority.activation.is_some()
                || authority.head.journal_tip != authority.head.committed_hash =>
            {
                return Err(err("independent recovery proof is held"));
            }
            None => None,
        };
        let (head, extra) = match &ending {
            Some(ending) => (
                settled(&ending.end),
                vec![ending.prepare.clone(), ending.end.clone()],
            ),
            None => (authority.head.clone(), Vec::new()),
        };
        let (journal, bytes) = self.chain_to(&head, true, &extra)?;
        Ok(OfflineProof {
            head,
            journal,
            bytes,
            ending,
        })
    }

    /// The commit or abort that ends the authority's pending `prepare`.
    fn end_of(&self, authority: &Authority, prepare: &Record) -> Result<Record> {
        let head = &authority.head;
        if !matches!(prepare.state, RecordState::Prepared)
            || prepare.predecessor.as_deref() != Some(head.committed_hash.as_str())
            || record_hash(prepare) != head.journal_tip
        {
            return Err(err("invalid independent prepare"));
        }
        if let Some(activation) = &authority.activation
            && self.reserved_image_survives(activation)
        {
            return Err(err(
                "a restore is already reserved and its image is still here; finish it with \
                 `trackex-hub recovery resume-activation`",
            ));
        }
        let local: Vec<Record> = match self.local_journal()? {
            Some(bytes) => {
                serde_json::from_slice::<Journal>(&bytes)
                    .map_err(|_| err("the local replay journal is malformed; recovery is held"))?
                    .records
            }
            None => Vec::new(),
        };
        let commit = committed(prepare);
        if authority.activation.is_some() || self.published(&local, &commit)? {
            return Ok(commit);
        }
        let base = match local
            .iter()
            .find(|record| record_hash(record) == head.committed_hash)
        {
            Some(record) => record.clone(),
            None => records::find(self.records.as_deref(), &head.committed_hash)
                .map_err(err)?
                .ok_or_else(|| err(format!("replay record {} is missing", head.committed_hash)))?,
        };
        let abort = aborted(&base, prepare);
        if self.published(&local, &abort)? || !self.replayable(prepare) {
            Ok(abort)
        } else {
            Ok(commit)
        }
    }

    /// Whether the store or the `local` journal records already hold `record`.
    pub(super) fn published(&self, local: &[Record], record: &Record) -> Result<bool> {
        let hash = record_hash(record);
        if local.iter().any(|local| record_hash(local) == hash) {
            return Ok(true);
        }
        records::find(self.records.as_deref(), &hash)
            .map(|found| found.is_some())
            .map_err(err)
    }

    /// Whether the effects of `prepare` are recorded outside the database, so a stage can replay
    /// them.
    fn replayable(&self, prepare: &Record) -> bool {
        if let Some(receipt) = &prepare.input_receipt {
            // One that is there but cannot be read makes the stage fail instead.
            self.records
                .as_ref()
                .is_some_and(|root| !is_missing(&root.join(&receipt.delta_digest)))
        } else if let Some(receipt) = &prepare.migration_receipt {
            receipt.transforms.is_empty()
        } else {
            prepare.receipt.is_some() || prepare.deletion_receipt.is_some()
        }
    }

    /// Whether the exact image `activation` reserved is still beside the database or already in its
    /// place, so the interrupted restore can be finished instead.
    fn reserved_image_survives(&self, activation: &Activation) -> bool {
        let candidate = self
            .db_path
            .parent()
            .map(|parent| parent.join(&activation.candidate_name));
        candidate
            .iter()
            .chain([&self.db_path])
            .any(|path| file_hash(path).is_ok_and(|hash| hash == activation.candidate_hash))
    }

    /// Settle the authority on `ending`, whose state a staged image was just proved to hold.
    /// `journal` is the chain that ends on it. Interrupted at any point, the pending prepare or the
    /// settled head still leads to the same chain, so the activation can be run again.
    pub(super) fn settle_ending(&self, journal: &Journal, ending: &Ending) -> Result<()> {
        let mut authority = self.read_authority()?;
        if authority.enrolling
            || authority.pending.as_ref().map(record_hash) != Some(record_hash(&ending.prepare))
        {
            return Err(err("recovery authority changed"));
        }
        self.write_journal(journal)?;
        self.replicate(&[&ending.prepare, &ending.end])?;
        authority.head = settled(&ending.end);
        authority.pending = None;
        authority.activation = None;
        self.write_authority(&authority)
    }
}
