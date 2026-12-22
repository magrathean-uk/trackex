//! Both ingest routes end to end through the router, including the private Watch privacy-gap
//! decoder of `POST /v1/ingest/watch-gaps`: any body answers 200 or an agreed 400, never a 5xx.
//! The first byte picks the route. The temp-dir hub is rebuilt every few thousand inputs.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| harness::routes::ingest_routes(data));
