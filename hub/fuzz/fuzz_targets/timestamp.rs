//! Ingest timestamp parser: never panics, and an accepted timestamp names the same local wall
//! clock when formatted back by the hub's independent formatter.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::ingest::timestamp(data));
