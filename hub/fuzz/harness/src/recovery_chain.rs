//! Structure-aware recovery-journal oracle. The input is decoded into a plan that builds a valid
//! witness chain (genesis, then a prepare plus its commit or abort for every revision, with the
//! four receipt kinds, generation bumps and schema migrations), so the fuzzer reaches the chain
//! rules that a mutated JSON file almost never satisfies (every record hashes its predecessor).
//!
//! Properties:
//! 1. the chain verifies against the head of its last settled record and is returned whole;
//! 2. committed records are never lost: every shorter prefix is refused against the full head,
//!    accepted against its own last settled record's head, and an unresolved tail (a prepare
//!    with no commit) is refused with `UnresolvedTail`;
//! 3. a journal with a dangling prepare past the trusted head is refused;
//! 4. tampering is detected: changing any field of any record, deleting, duplicating or
//!    swapping records never verifies against the original head.

use arbitrary::{Arbitrary, Unstructured};
use hub::recovery::{
    DeletionReceipt, ImportUndoReceipt, InputReceipt, MigrationReceipt, PointKey, PurgedRun,
    Record, RecordState, UndoFlag, record_hash, verify_journal,
};

use crate::recovery_journal::{assert_same_records, check_prefixes, head_of};

/// Most revisions one plan builds (each is two records).
pub const MAX_STEPS: usize = 12;

#[derive(Debug, Arbitrary)]
struct Plan {
    steps: Vec<Step>,
    dangling_prepare: bool,
    tamper: Tamper,
}

#[derive(Debug, Arbitrary)]
struct Step {
    kind: Kind,
    abort: bool,
    seed: u64,
}

#[derive(Debug, Arbitrary)]
enum Kind {
    NewDigest,
    GenerationBump,
    Import {
        keys: u8,
        source: u8,
    },
    Deletion {
        removed: u8,
        suppressed: u8,
        flags: u8,
        purged_runs: u8,
    },
    Input {
        received: u16,
        added: u16,
        dropped: u16,
        breaks: u16,
        submitter: bool,
    },
    Migration {
        from: u8,
        span: u8,
        declared: u8,
    },
}

#[derive(Debug, Arbitrary)]
struct Tamper {
    record: u8,
    field: u8,
    structural: u8,
}

fn hash_of(n: u64) -> String {
    format!("{n:064x}")
}

struct Builder {
    records: Vec<Record>,
    last: Record,
    last_hash: String,
    ops: u64,
    schema: Option<u32>,
}

impl Builder {
    fn new() -> Self {
        let genesis = Record {
            identity: "fuzz-identity".into(),
            generation: 0,
            revision: 0,
            predecessor: None,
            digest: hash_of(1),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        };
        let last_hash = record_hash(&genesis);
        Self {
            records: vec![genesis.clone()],
            last: genesis,
            last_hash,
            ops: 0,
            schema: None,
        }
    }

    fn operation_id(&mut self) -> String {
        self.ops += 1;
        format!("op-{}", self.ops)
    }

    /// A prepare that follows the last settled record.
    fn prepare(&mut self, step: &Step) -> Record {
        let revision = self.last.revision + 1;
        let cutoff = self.last.revision;
        let mut p = Record {
            identity: self.last.identity.clone(),
            generation: self.last.generation,
            revision,
            predecessor: Some(self.last_hash.clone()),
            digest: self.last.digest.clone(),
            state: RecordState::Prepared,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        };
        let new_digest = hash_of(step.seed | 2);
        match step.kind {
            Kind::NewDigest => p.digest = new_digest,
            Kind::GenerationBump => p.generation += 1,
            Kind::Import { keys, source } => {
                p.digest = new_digest;
                let base = 1_781_000_000_000_i64;
                p.receipt = Some(ImportUndoReceipt {
                    operation_id: self.operation_id(),
                    source: ["health", "gpx", "timeline"][usize::from(source) % 3].into(),
                    run: "run-1".into(),
                    requested: (0..=i64::from(keys % 8)).map(|i| base + i * 1000).collect(),
                    cutoff,
                    revision,
                    removed: vec![base],
                    suppressed: Vec::new(),
                    kept: Vec::new(),
                    flags: Vec::new(),
                });
            }
            Kind::Deletion {
                removed,
                suppressed,
                flags,
                purged_runs,
            } => {
                p.digest = new_digest;
                let key = |i: u8| PointKey {
                    device_id: format!("dev-{i}"),
                    ts_ms: 1_781_000_000_000 + i64::from(i),
                    source: "phone".into(),
                };
                p.deletion_receipt = Some(DeletionReceipt {
                    operation_id: self.operation_id(),
                    request_digest: hash_of(step.seed ^ 0xabcd),
                    cutoff,
                    revision,
                    removed: (0..removed % 4).map(key).collect(),
                    suppressed: (0..suppressed % 4).map(key).collect(),
                    flags: (0..flags % 3)
                        .map(|i| UndoFlag {
                            device_id: format!("dev-{i}"),
                            ts_ms: 1_781_000_000_000,
                            source: "phone".into(),
                            old_break: false,
                            old_keep: true,
                            new_break: true,
                            new_keep: false,
                        })
                        .collect(),
                    purged_runs: (0..purged_runs % 3)
                        .map(|i| PurgedRun {
                            // A client may send any text as its device ID, or none.
                            device_id: ["", "my_phone"][usize::from(i)].into(),
                            from_ms: 1_781_000_000_000,
                            to_ms: 1_781_000_000_000 + i64::from(i),
                        })
                        .collect(),
                });
            }
            Kind::Input {
                received,
                added,
                dropped,
                breaks,
                submitter,
            } => {
                p.digest = new_digest;
                let received = usize::from(received) % 1001;
                let added = usize::from(added) % (received + 1);
                let dropped = usize::from(dropped) % (received - added + 1);
                let breaks = usize::from(breaks) % (received + 1);
                p.input_receipt = Some(InputReceipt {
                    operation_id: self.operation_id(),
                    request_digest: hash_of(step.seed ^ 0x1234),
                    delta_digest: hash_of(step.seed ^ 0x5678),
                    cutoff,
                    revision,
                    received,
                    added,
                    dropped_deleted: dropped,
                    breaks,
                    submitter: submitter.then(|| "watch-a".to_owned()),
                });
            }
            Kind::Migration {
                from,
                span,
                declared,
            } => {
                let from_v = self.schema.unwrap_or(u32::from(from % 8));
                let to_v = from_v + 1 + u32::from(span % 4);
                let transforms: Vec<u32> = (from_v + 1..=to_v)
                    .filter(|v| declared >> (v - from_v - 1) & 1 == 1)
                    .collect();
                if transforms.is_empty() {
                    // Nothing declared: the logical history must stay as it was.
                } else {
                    p.digest = new_digest;
                }
                p.migration_receipt = Some(MigrationReceipt {
                    from: from_v,
                    to: to_v,
                    transforms,
                });
            }
        }
        p
    }

    fn settle(&mut self, prepare: Record, abort: bool) {
        let prepare_hash = record_hash(&prepare);
        let abort = abort && prepare.generation == self.last.generation;
        let settled = if abort {
            Record {
                identity: self.last.identity.clone(),
                generation: self.last.generation,
                revision: self.last.revision,
                predecessor: Some(prepare_hash),
                digest: self.last.digest.clone(),
                state: RecordState::Aborted,
                receipt: None,
                deletion_receipt: None,
                input_receipt: None,
                migration_receipt: None,
            }
        } else {
            Record {
                state: RecordState::Committed,
                predecessor: Some(prepare_hash),
                ..prepare.clone()
            }
        };
        if !abort && let Some(m) = &settled.migration_receipt {
            self.schema = Some(m.to);
        }
        if prepare.generation != self.last.generation {
            // A restore may leave any schema, so the next migration starts where the plan says.
            self.schema = None;
        }
        self.records.push(prepare);
        self.records.push(settled.clone());
        self.last_hash = record_hash(&settled);
        self.last = settled;
    }
}

fn encode(records: &[Record]) -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({ "version": 1, "records": records })).unwrap()
}

fn flip(hash: &str) -> String {
    let mut s = hash.to_owned();
    let first = if s.starts_with('0') { '1' } else { '0' };
    s.replace_range(0..1, &first.to_string());
    s
}

/// Changes one field of `r` so that its serialisation differs.
fn tamper_field(r: &mut Record, field: u8) {
    match field % 9 {
        0 => r.digest = flip(&r.digest),
        1 => r.revision = r.revision.wrapping_add(1),
        2 => r.generation = r.generation.wrapping_add(1),
        3 => r.identity.push('x'),
        4 => {
            r.predecessor = match r.predecessor.take() {
                None => Some(hash_of(7)),
                Some(_) => None,
            }
        }
        5 => {
            r.state = match r.state {
                RecordState::Committed => RecordState::Prepared,
                RecordState::Prepared => RecordState::Aborted,
                RecordState::Aborted => RecordState::Committed,
            }
        }
        6 => {
            r.receipt = match r.receipt.take() {
                None => Some(ImportUndoReceipt {
                    operation_id: "op-t".into(),
                    source: "gpx".into(),
                    run: "run-t".into(),
                    requested: vec![1_781_000_000_000],
                    cutoff: 0,
                    revision: r.revision,
                    removed: Vec::new(),
                    suppressed: Vec::new(),
                    kept: Vec::new(),
                    flags: Vec::new(),
                }),
                Some(_) => None,
            }
        }
        7 => {
            if let Some(i) = r.input_receipt.as_mut() {
                i.received += 1;
            } else if let Some(d) = r.deletion_receipt.as_mut() {
                d.cutoff += 1;
            } else if let Some(i) = r.receipt.as_mut() {
                i.run.push('x');
            } else if let Some(m) = r.migration_receipt.as_mut() {
                m.to += 1;
            } else {
                r.deletion_receipt = Some(DeletionReceipt {
                    operation_id: "op-t".into(),
                    request_digest: hash_of(9),
                    cutoff: 0,
                    revision: r.revision,
                    removed: Vec::new(),
                    suppressed: Vec::new(),
                    flags: Vec::new(),
                    purged_runs: Vec::new(),
                });
            }
        }
        _ => {
            r.migration_receipt = match r.migration_receipt.take() {
                None => Some(MigrationReceipt {
                    from: 0,
                    to: 1,
                    transforms: Vec::new(),
                }),
                Some(_) => None,
            }
        }
    }
}

fn run(plan: Plan) {
    let mut b = Builder::new();
    for step in plan.steps.iter().take(MAX_STEPS) {
        let prepare = b.prepare(step);
        b.settle(prepare, step.abort);
    }
    let head = head_of(&b.last);
    let full = encode(&b.records);

    // 1. a valid chain verifies and comes back whole.
    let journal = verify_journal(Some(&head), Some(&full)).unwrap_or_else(|e| {
        panic!(
            "valid chain refused ({e:?}): {}",
            String::from_utf8_lossy(&full)
        )
    });
    assert_same_records(&journal.records, &b.records, "valid chain");

    // 2. truncation never loses a committed record silently.
    check_prefixes(&b.records, &head);

    // 3. a prepare past the trusted head must be refused.
    if plan.dangling_prepare {
        let step = Step {
            kind: Kind::NewDigest,
            abort: false,
            seed: 99,
        };
        let mut dangling = b.records.clone();
        dangling.push(b.prepare(&step));
        let verdict = verify_journal(Some(&head), Some(&encode(&dangling)));
        assert!(
            verdict.is_err(),
            "a journal with an unsettled tail verified"
        );
    }

    // 4. tampering is detected.
    let n = b.records.len();
    let idx = usize::from(plan.tamper.record) % n;
    let mut changed = b.records.clone();
    tamper_field(&mut changed[idx], plan.tamper.field);
    assert!(
        verify_journal(Some(&head), Some(&encode(&changed))).is_err(),
        "tampered record {idx} (field {}) verified",
        plan.tamper.field % 9
    );
    let mut structural = b.records.clone();
    let what = match plan.tamper.structural % 3 {
        0 => {
            structural.remove(idx);
            "removed"
        }
        1 => {
            structural.insert(idx, b.records[idx].clone());
            "duplicated"
        }
        _ => {
            let other = (idx + 1) % n;
            if record_hash(&b.records[idx]) == record_hash(&b.records[other]) {
                return;
            }
            structural.swap(idx, other);
            "swapped"
        }
    };
    let verdict = verify_journal(Some(&head), Some(&encode(&structural)));
    assert!(
        verdict.is_err(),
        "a journal with record {idx} {what} verified"
    );
}

/// Entry point: any bytes; those that decode into a plan run the oracle.
pub fn recovery_chain(data: &[u8]) {
    let mut u = Unstructured::new(data);
    if let Ok(plan) = Plan::arbitrary(&mut u) {
        run(plan);
    }
}
