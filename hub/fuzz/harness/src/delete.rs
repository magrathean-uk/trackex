//! Delete-area and delete-keys body decoders.

use hub::api::{delete::parse_circle, delete_keys::parse_keys};
use hub::auth::iso_utc_ms;
use serde_json::json;

/// Never panic and refuse with a 4xx.
pub fn delete_bodies(data: &[u8]) {
    if let Err(e) = parse_circle(data) {
        assert_eq!(e.status.as_u16(), 400);
    }
    if let Err(e) = parse_keys(data) {
        assert!(e.status.is_client_error(), "{}", e.status);
    }
}

/// An accepted body, written out again in canonical form, is accepted as the same value.
pub fn delete_roundtrip(data: &[u8]) {
    if let Ok(circle) = parse_circle(data) {
        let body = serde_json::to_vec(&json!({
            "lat": circle.lat,
            "lon": circle.lon,
            "radius_m": circle.radius_m,
        }))
        .unwrap();
        let again = parse_circle(&body)
            .unwrap_or_else(|e| panic!("canonical circle refused: {} {}", e.code, e.message));
        assert_eq!(again, circle);
    }
    if let Ok(set) = parse_keys(data) {
        let stamps: Vec<String> = set.ts_ms.iter().map(|ms| iso_utc_ms(*ms)).collect();
        let body = serde_json::to_vec(&json!({
            "source": set.source.as_str(),
            "run": set.run,
            "timestamps": stamps,
        }))
        .unwrap();
        let again = parse_keys(&body)
            .unwrap_or_else(|e| panic!("canonical key set refused: {} {}", e.code, e.message));
        assert_eq!(again, set);
    }
}
