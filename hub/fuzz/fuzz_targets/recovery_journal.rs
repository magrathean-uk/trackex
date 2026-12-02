//! Recovery receipt and status parsing: the witness journal (with its input, deletion and
//! import-undo receipts), the trusted head and the private input delta. Never panics. When the
//! input parses as a journal, the head is taken from its last record so verification runs deep.
#![no_main]

use hub::api::ingest::InputDelta;
use hub::recovery::{Journal, TrustedHead, record_hash, verify_journal};
use libfuzzer_sys::fuzz_target;

const ZERO: &str = "0000000000000000000000000000000000000000000000000000000000000000";

fuzz_target!(|data: &[u8]| {
    let _ = serde_json::from_slice::<TrustedHead>(data);
    if let Ok(delta) = serde_json::from_slice::<InputDelta>(data) {
        // A delta that parses must serialise again (the witness hashes and stores it).
        let _ = serde_json::to_vec(&delta).unwrap();
    }
    let head = match serde_json::from_slice::<Journal>(data) {
        Ok(j) if !j.records.is_empty() => {
            let last = j.records.last().unwrap();
            let hash = record_hash(last);
            TrustedHead {
                identity: last.identity.clone(),
                generation: last.generation,
                revision: last.revision,
                committed_hash: hash.clone(),
                journal_tip: hash,
            }
        }
        _ => TrustedHead {
            identity: "fuzz".into(),
            generation: 0,
            revision: 0,
            committed_hash: ZERO.into(),
            journal_tip: ZERO.into(),
        },
    };
    let _ = verify_journal(Some(&head), Some(data));
});
