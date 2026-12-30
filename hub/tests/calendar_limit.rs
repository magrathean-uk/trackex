//! New points need a UTC date and a local date in years 0001 to 9999; deletion keys may still name
//! year 0000. The fixtures are the ones `tools/contract` and the phone's tests read.

use hub::geo::{is_after_last_date, is_before_first_date};

/// 0001-01-01T00:00:00.000Z.
const FIRST_MS: i64 = -62_135_596_800_000;
/// 9999-12-31T23:59:59.999Z.
const LAST_MS: i64 = 253_402_300_799_999;

fn outside(ts_ms: i64, offset_min: i32) -> bool {
    is_before_first_date(ts_ms, offset_min) || is_after_last_date(ts_ms, offset_min)
}

/// The offset may come apart from the timestamp, so both ends are judged on both clocks.
#[test]
fn an_offset_cannot_move_a_point_out_of_years_1_to_9999() {
    for (ts_ms, offset_min) in [
        (FIRST_MS, 0),
        (FIRST_MS, 840),
        (FIRST_MS + 840 * 60_000, -840),
        (LAST_MS, 0),
        (LAST_MS, -840),
        (LAST_MS - 840 * 60_000, 840),
    ] {
        assert!(!outside(ts_ms, offset_min), "{ts_ms} {offset_min}");
    }
    for (ts_ms, offset_min) in [
        (FIRST_MS - 1, 60),
        (FIRST_MS, -1),
        (LAST_MS + 1, -60),
        (LAST_MS, 1),
        (LAST_MS - 840 * 60_000 + 1, 840),
    ] {
        assert!(outside(ts_ms, offset_min), "{ts_ms} {offset_min}");
    }
}
