//! What is missing from the deltas root, and removing the part of it a newer package replaces.

use super::{Result, Witness, err, is_missing, publish, read_private};
use crate::recovery::{InputReceipt, RecordState, records, valid_hash};
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    fs::{self, File},
    path::Path,
};

/// Says up to which revision the input deltas were removed on purpose, so their absence is neither
/// reported as a loss nor taken for a damaged store.
const PRUNED: &str = "pruned.json";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pruned {
    version: u32,
    identity: String,
    revision: u64,
}

/// The revision up to which the deltas of `identity` were pruned from `root`; 0 when never.
fn pruned_through(root: &Path, identity: &str) -> Result<u64> {
    let path = root.join(PRUNED);
    if is_missing(&path) {
        return Ok(0);
    }
    let pruned: Pruned = serde_json::from_slice(&read_private(&path)?).map_err(err)?;
    if pruned.version != 1 {
        return Err(err("unknown pruned delta record version"));
    }
    Ok(if pruned.identity == identity {
        pruned.revision
    } else {
        0
    })
}

/// Whether the delta of this committed input was removed on purpose.
pub(super) fn pruned(root: &Path, identity: &str, receipt: &InputReceipt) -> Result<bool> {
    Ok(is_missing(&root.join(&receipt.delta_digest))
        && receipt.revision <= pruned_through(root, identity)?)
}

/// What [`Witness::prune_deltas`] removed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrunedDeltas {
    pub removed: usize,
    /// The revision of the package: older packages can no longer be staged.
    pub revision: u64,
}

impl Witness {
    /// Warnings for an operator about records or deltas the proved history should have in the
    /// deltas root and that are not there. The hub still serves: a history enrolled before the
    /// record store existed looks the same, and its next snapshot completes it.
    pub fn replay_gaps(&self) -> Result<Vec<String>> {
        let Some(root) = &self.records else {
            return Ok(Vec::new());
        };
        let head = self.read_authority()?.head;
        let journal = self
            .current_journal(&head)?
            .map_err(|held| err(format!("admission held: {held:?}")))?;
        let mut warnings = Vec::new();
        let missing = records::missing(root, &journal.journal).map_err(err)?;
        if missing > 0 {
            warnings.push(format!(
                "{missing} of {} replay records are missing from {}. Until they are back, a \
                 rolled-back database volume cannot be rebuilt, and an older copy of the database \
                 and authority together may go unnoticed. Stop the hub and run `trackex-hub \
                 recovery snapshot`, which writes them again",
                journal.journal.records.len(),
                root.join(records::RECORDS).display()
            ));
        }
        let names = records::names(root).map_err(err)?;
        let pruned = pruned_through(root, &head.identity)?;
        // Several inputs can share one content-addressed file: count each missing file once.
        let mut lost = HashSet::new();
        let last_lost = journal
            .journal
            .records
            .iter()
            .filter(|record| matches!(record.state, RecordState::Committed))
            .filter_map(|record| record.input_receipt.as_ref())
            .filter(|receipt| receipt.revision > pruned && !names.contains(&receipt.delta_digest))
            .map(|receipt| {
                lost.insert(receipt.delta_digest.as_str());
                receipt.revision
            })
            .max();
        if let Some(last) = last_lost {
            warnings.push(format!(
                "{} accepted input files are missing from {}, so a package from before revision \
                 {last} can no longer be staged. Keep one from that revision or later: run \
                 `trackex-hub recovery snapshot` if you have none",
                lost.len(),
                root.display()
            ));
        }
        Ok(warnings)
    }

    /// Remove the input deltas that the witnessed `package` replaces, with the service stopped.
    ///
    /// A delta holds the coordinates of its batch, also of points deleted since. Only a stage from
    /// an older package needs those up to the package's revision, so the owner gives up the older
    /// packages for them. Deltas no committed revision refers to (an aborted revision, a killed
    /// write, a history enrolled again) go too. The mark that says so is durable before the first
    /// file goes, and a run that was interrupted is simply repeated.
    pub fn prune_deltas(&self, conn: &mut Connection, package: &Path) -> Result<PrunedDeltas> {
        let root = self
            .records
            .as_ref()
            .ok_or_else(|| err("no deltas root configured"))?;
        let proved = self.prove(conn)?;
        let base = crate::backup::recovery::verify(
            package,
            Some(&proved.head),
            Some(&proved.journal.bytes),
        )
        .map_err(err)?;
        let needed: HashSet<&str> = proved
            .journal
            .journal
            .records
            .iter()
            .filter(|record| {
                matches!(record.state, RecordState::Committed) && record.revision > base.revision
            })
            .filter_map(|record| record.input_receipt.as_ref())
            .map(|receipt| receipt.delta_digest.as_str())
            .collect();
        let revision = base
            .revision
            .max(pruned_through(root, &proved.head.identity)?);
        let mark = Pruned {
            version: 1,
            identity: proved.head.identity.clone(),
            revision,
        };
        publish(root, PRUNED, &serde_json::to_vec(&mark).map_err(err)?)?;
        let mut removed = 0;
        for entry in fs::read_dir(root).map_err(err)? {
            let entry = entry.map_err(err)?;
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            // A write killed before its rename leaves `.<hash>-<id>`, which holds the same points.
            let unfinished = name
                .strip_prefix('.')
                .and_then(|rest| rest.get(..64))
                .is_some_and(valid_hash);
            let replaced = valid_hash(name) && !needed.contains(name);
            if (unfinished || replaced) && entry.file_type().map_err(err)?.is_file() {
                fs::remove_file(entry.path()).map_err(err)?;
                removed += 1;
            }
        }
        File::open(root)
            .and_then(|dir| dir.sync_all())
            .map_err(err)?;
        Ok(PrunedDeltas { removed, revision })
    }
}
