//! Delete-area and delete-keys body decoders: never panic and refuse with a 4xx.
#![no_main]

use hub::api::{delete::parse_circle, delete_keys::parse_keys};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Err(e) = parse_circle(data) {
        assert_eq!(e.status.as_u16(), 400);
    }
    if let Err(e) = parse_keys(data) {
        assert!(e.status.is_client_error(), "{}", e.status);
    }
});
