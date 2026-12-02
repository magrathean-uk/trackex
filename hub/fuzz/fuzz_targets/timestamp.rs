//! Ingest timestamp parser: never panics, and an accepted timestamp names the same local wall
//! clock when formatted back by the hub's independent formatter.
#![no_main]

use hub::api::ingest::parse_timestamp;
use hub::auth::iso_utc_ms;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let Ok(s) = std::str::from_utf8(data) else {
        return;
    };
    if let Ok((utc_ms, offset_min)) = parse_timestamp(s) {
        assert!((-840..=840).contains(&offset_min), "{s:?}");
        let local = iso_utc_ms(utc_ms + i64::from(offset_min) * 60_000);
        assert_eq!(&local[..10], &s[..10], "{s:?}");
        assert_eq!(&local[11..19], &s[11..19], "{s:?}");
    }
});
