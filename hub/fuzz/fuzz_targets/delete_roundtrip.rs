//! Delete-area and delete-keys bodies: an accepted body written out in canonical form is accepted
//! again as the same value.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::delete::delete_roundtrip(data));
