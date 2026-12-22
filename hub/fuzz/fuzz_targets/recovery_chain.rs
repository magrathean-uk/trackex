//! Structure-aware witness journal oracle: valid chains verify, truncation never loses a
//! committed record, tampering is always refused.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::recovery_chain::recovery_chain(data));
