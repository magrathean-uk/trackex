//! Recovery receipt and status parsing: the witness journal (with its input, deletion and
//! import-undo receipts), the trusted head and the private input delta. Never panics. When the
//! input parses as a journal, the head is taken from its last record so verification runs deep.
//!
//! Properties checked on top of "never panics":
//! * parsing then serialising a record keeps its hash, and an `InputDelta` serialises stably;
//! * a journal that verifies against the head of its last record is returned whole: the same
//!   records, in the same order, with the same serialisation;
//! * truncation never loses a committed record silently: every shorter prefix of a verified
//!   journal is refused against the full journal's head, and is accepted against its own last
//!   record's head exactly when that record is settled (a commit or an abort);
//! * a byte-level truncation of the input is refused against the full head, unless the cut
//!   removed nothing the parser needs (trailing whitespace).

use hub::api::ingest::InputDelta;
use hub::recovery::{Held, Journal, Record, TrustedHead, record_hash, verify_journal};

const ZERO: &str = "0000000000000000000000000000000000000000000000000000000000000000";

/// Longest journal whose prefixes are all re-verified (the check is quadratic).
const MAX_PREFIX_CHECK: usize = 64;

pub fn head_of(last: &Record) -> TrustedHead {
    let hash = record_hash(last);
    TrustedHead {
        identity: last.identity.clone(),
        generation: last.generation,
        revision: last.revision,
        committed_hash: hash.clone(),
        journal_tip: hash,
    }
}

fn encode(records: &[Record]) -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({ "version": 1, "records": records })).unwrap()
}

/// Fails unless `actual` holds the records of `expected`, in order, each serialising to the same
/// bytes. An equal count is not enough: a reordered or changed journal is not the one verified.
pub(crate) fn assert_same_records(actual: &[Record], expected: &[Record], context: &str) {
    assert_eq!(
        actual.len(),
        expected.len(),
        "{context}: record count differs"
    );
    for (i, (a, e)) in actual.iter().zip(expected).enumerate() {
        assert_eq!(
            serde_json::to_vec(a).unwrap(),
            serde_json::to_vec(e).unwrap(),
            "{context}: record {i} differs"
        );
    }
}

/// Truncation properties of a journal that verifies against the head of its last record.
pub fn check_prefixes(records: &[Record], full_head: &TrustedHead) {
    if records.len() > MAX_PREFIX_CHECK {
        return;
    }
    for k in 1..records.len() {
        let bytes = encode(&records[..k]);
        assert!(
            verify_journal(Some(full_head), Some(&bytes)).is_err(),
            "a journal cut to {k} of {} records verified against the full head",
            records.len()
        );
        let own = head_of(&records[k - 1]);
        let verdict = verify_journal(Some(&own), Some(&bytes));
        if records[k - 1].state.is_settled() {
            let j =
                verdict.unwrap_or_else(|e| panic!("settled prefix of {k} records refused: {e:?}"));
            assert_same_records(&j.records, &records[..k], "settled prefix");
        } else {
            assert_eq!(
                verdict.err(),
                Some(Held::UnresolvedTail),
                "a prefix ending in a prepare must be an unresolved tail"
            );
        }
    }
}

pub fn recovery_journal(data: &[u8]) {
    let _ = serde_json::from_slice::<TrustedHead>(data);
    if let Ok(delta) = serde_json::from_slice::<InputDelta>(data) {
        // A delta that parses must serialise again (the witness hashes and stores it), and a
        // second pass must reproduce the first byte for byte.
        let first = serde_json::to_vec(&delta).unwrap();
        let again: InputDelta = serde_json::from_slice(&first).expect("delta reparse");
        assert_eq!(serde_json::to_vec(&again).unwrap(), first);
    }
    let parsed = serde_json::from_slice::<Journal>(data).ok();
    let head = match &parsed {
        Some(j) if !j.records.is_empty() => {
            for record in &j.records {
                let reparsed: Record =
                    serde_json::from_slice(&serde_json::to_vec(record).unwrap()).unwrap();
                assert_eq!(record_hash(&reparsed), record_hash(record));
            }
            head_of(j.records.last().unwrap())
        }
        _ => TrustedHead {
            identity: "fuzz".into(),
            generation: 0,
            revision: 0,
            committed_hash: ZERO.into(),
            journal_tip: ZERO.into(),
        },
    };
    let verdict = verify_journal(Some(&head), Some(data));
    if let (Ok(verified), Some(parsed)) = (&verdict, &parsed) {
        assert_same_records(&verified.records, &parsed.records, "verified journal");
        check_prefixes(&parsed.records, &head);
    }
    if let Some(parsed) = parsed.filter(|j| !j.records.is_empty()) {
        for cut in [
            data.len() / 4,
            data.len() / 2,
            data.len() * 7 / 8,
            data.len() - 1,
        ] {
            if let Ok(j) = verify_journal(Some(&head), Some(&data[..cut])) {
                let context = format!(
                    "a byte-truncated journal ({cut} of {} bytes) verified",
                    data.len()
                );
                assert_same_records(&j.records, &parsed.records, &context);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use hub::recovery::RecordState;

    use super::*;

    fn record(revision: u64) -> Record {
        Record {
            identity: "test-identity".into(),
            generation: 0,
            revision,
            predecessor: None,
            digest: format!("{:064x}", revision + 1),
            state: RecordState::Committed,
            receipt: None,
            deletion_receipt: None,
            input_receipt: None,
            migration_receipt: None,
        }
    }

    #[test]
    fn identical_records_pass() {
        let records = [record(0), record(1)];
        assert_same_records(&records, &records.clone(), "test");
    }

    #[test]
    #[should_panic(expected = "test: record 0 differs")]
    fn reordered_records_of_equal_count_fail() {
        assert_same_records(&[record(1), record(0)], &[record(0), record(1)], "test");
    }

    #[test]
    #[should_panic(expected = "test: record 1 differs")]
    fn a_changed_record_of_equal_count_fails() {
        let mut changed = record(1);
        changed.digest = ZERO.into();
        assert_same_records(&[record(0), changed], &[record(0), record(1)], "test");
    }

    #[test]
    #[should_panic(expected = "test: record count differs")]
    fn a_missing_record_fails() {
        assert_same_records(&[record(0)], &[record(0), record(1)], "test");
    }

    #[test]
    fn a_whole_journal_passes_the_oracle() {
        // The trailing newline lets the shortest byte cut verify, so that comparison runs too.
        let mut bytes = encode(&[record(0)]);
        bytes.push(b'\n');
        recovery_journal(&bytes);
    }
}
