//! Recovery receipt and status parsing: the witness journal (with its input, deletion and
//! import-undo receipts), the trusted head and the private input delta. Never panics; record
//! hashes and deltas round-trip; a truncated journal never verifies against the full head.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::recovery_journal::recovery_journal(data));
