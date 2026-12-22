//! Delete-area and delete-keys body decoders: never panic and refuse with a 4xx.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::delete::delete_bodies(data));
