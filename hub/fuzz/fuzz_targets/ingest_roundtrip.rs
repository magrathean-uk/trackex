//! Accepted ingest batches re-serialise (Overland body, recovery input delta) and decode to the
//! same points.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::ingest::ingest_roundtrip(data));
