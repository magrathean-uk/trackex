//! `POST /v1/ingest/overland` body decoder: never panics; a refusal is a 400 with an agreed code;
//! an accepted batch holds 1 to MAX_FEATURES points with in-range coordinates.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::ingest::ingest_overland(data));
