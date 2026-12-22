//! `POST /v1/ingest/overland` body decoder and the ingest timestamp parser.

use hub::api::ingest::{InputDelta, MAX_FEATURES, parse_batch, parse_timestamp};
use hub::auth::iso_utc_ms;
use hub::store::points::NewPoint;
use serde_json::{Value, json};

/// Never panics; a refusal is a 400 with an agreed code; an accepted batch holds 1 to
/// `MAX_FEATURES` points with in-range coordinates.
pub fn ingest_overland(data: &[u8]) {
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
}

/// Never panics, and an accepted timestamp names the same local wall clock when formatted back
/// by the hub's independent formatter.
pub fn timestamp(data: &[u8]) {
    let Ok(s) = std::str::from_utf8(data) else {
        return;
    };
    if let Ok((utc_ms, offset_min)) = parse_timestamp(s) {
        assert!((-840..=840).contains(&offset_min), "{s:?}");
        let local = iso_utc_ms(utc_ms + i64::from(offset_min) * 60_000);
        assert_eq!(&local[..10], &s[..10], "{s:?}");
        assert_eq!(&local[11..19], &s[11..19], "{s:?}");
    }
}

/// `+hh:mm` or `-hh:mm`.
fn offset_text(offset_min: i32) -> String {
    let sign = if offset_min < 0 { '-' } else { '+' };
    let abs = offset_min.unsigned_abs();
    format!("{sign}{:02}:{:02}", abs / 60, abs % 60)
}

/// The Overland GeoJSON batch that decodes back to exactly `points`.
fn overland_body(points: &[NewPoint]) -> Vec<u8> {
    let locations: Vec<Value> = points
        .iter()
        .map(|p| {
            let local = iso_utc_ms(p.ts_ms + i64::from(p.utc_offset_min) * 60_000);
            let local = local.strip_suffix('Z').expect("iso_utc_ms ends in Z");
            let mut props = json!({
                "timestamp": format!("{local}{}", offset_text(p.utc_offset_min)),
                "device_id": p.device_id,
                "trackex_source": p.source.as_str(),
                "horizontal_accuracy": p.horizontal_accuracy,
                "speed": p.speed,
                "course": p.course,
                "trackex_synthetic": p.synthetic,
                "trackex_break": p.break_before,
                "trackex_keep": p.keep,
            });
            let map = props.as_object_mut().unwrap();
            if let Some(altitude) = p.altitude {
                map.insert("altitude".into(), json!(altitude));
            }
            if let Some(event) = p.event {
                map.insert("trackex_event".into(), json!(event.as_str()));
            }
            if let Some(run) = &p.import_run {
                map.insert("trackex_import_run".into(), json!(run));
            }
            json!({
                "type": "Feature",
                "geometry": {"type": "Point", "coordinates": [p.lon, p.lat]},
                "properties": props,
            })
        })
        .collect();
    serde_json::to_vec(&json!({ "locations": locations })).unwrap()
}

/// Round trips for every accepted batch: the points serialised as an Overland body decode to the
/// same points, and as a recovery `InputDelta` (what the witness stores and hashes) they survive
/// a serialise-parse cycle byte for byte.
pub fn ingest_roundtrip(data: &[u8]) {
    let Ok(points) = parse_batch(data) else {
        return;
    };
    let again = parse_batch(&overland_body(&points))
        .unwrap_or_else(|e| panic!("re-emitted batch refused: {} {}", e.code, e.message));
    assert_eq!(again, points, "wire round trip changed the points");

    let delta = InputDelta {
        points: points.clone(),
        flags: Vec::new(),
        watch_privacy_gaps: Vec::new(),
    };
    let bytes = serde_json::to_vec(&delta).unwrap();
    let back: InputDelta = serde_json::from_slice(&bytes).expect("delta must parse again");
    assert_eq!(back.points, points, "delta round trip changed the points");
    assert_eq!(
        serde_json::to_vec(&back).unwrap(),
        bytes,
        "delta serialisation is not stable"
    );
}
