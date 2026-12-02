//! `POST /v1/ingest/overland` body decoder: never panics; a refusal is a 400 with an agreed code;
//! an accepted batch holds 1 to MAX_FEATURES points with in-range coordinates.
#![no_main]

use hub::api::ingest::{MAX_FEATURES, parse_batch};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    match parse_batch(data) {
        Ok(points) => {
            assert!((1..=MAX_FEATURES).contains(&points.len()));
            for p in &points {
                assert!((-90.0..=90.0).contains(&p.lat) && (-180.0..=180.0).contains(&p.lon));
                assert!(p.course < 360.0);
                assert!((-840..=840).contains(&p.utc_offset_min));
            }
        }
        Err(e) => {
            assert_eq!(e.status.as_u16(), 400);
            assert!(
                matches!(e.code, "invalid_body" | "too_many_features"),
                "{}",
                e.code
            );
        }
    }
});
