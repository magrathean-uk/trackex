//! A deleted position cannot be read out of the database file or its write-ahead log, whichever
//! deletion removed it and whichever kind of hub ran it: neither the numbers of the stored point
//! nor their text in the built lines.
#![cfg(unix)]

mod both;

use axum::http::StatusCode;
use both::Served;
use hub::geo::tiles::normalised;
use serde_json::json;

const DAY: &str = "2026-06-14";
/// The position that is deleted, with digits that occur nowhere else.
const LAT: f64 = 50.123_456_789;
const LON: f64 = 10.987_654_321;

/// Five fixes of one import, the third at (`LAT`, `LON`) off the line of the others, so that every
/// drawn line keeps it.
fn batch() -> String {
    let fixes = [
        (50.1200, 10.9800),
        (50.1215, 10.9850),
        (LAT, LON),
        (50.1230, 10.9900),
        (50.1200, 10.9950),
    ];
    let locations: Vec<_> = fixes
        .iter()
        .enumerate()
        .map(|(minute, (lat, lon))| {
            json!({
                "type": "Feature",
                "geometry": {"type": "Point", "coordinates": [lon, lat]},
                "properties": {
                    "timestamp": format!("{DAY}T09:{minute:02}:00Z"),
                    "device_id": "import",
                    "trackex_source": "gpx",
                    "trackex_import_run": "run-1"
                }
            })
        })
        .collect();
    json!({ "locations": locations }).to_string()
}

/// The files and forms the position can still be read from.
fn traces(hub: &Served) -> Vec<String> {
    let forms = [
        ("latitude", LAT.to_be_bytes().to_vec()),
        ("longitude", LON.to_be_bytes().to_vec()),
        ("latitude text", LAT.to_string().into_bytes()),
        ("longitude text", LON.to_string().into_bytes()),
    ];
    let mut found = Vec::new();
    for suffix in ["", "-wal"] {
        let mut path = hub.database.clone().into_os_string();
        path.push(suffix);
        let bytes = std::fs::read(path).unwrap_or_default();
        for (what, form) in &forms {
            if bytes.windows(form.len()).any(|w| w == form.as_slice()) {
                found.push(format!("{what} in hub.sqlite{suffix}"));
            }
        }
    }
    found
}

#[tokio::test]
async fn no_deletion_leaves_the_position_in_the_database_or_its_log() {
    let day = format!("/v1/days/{DAY}");
    let area = json!({"lat": LAT, "lon": LON, "radius_m": 10}).to_string();
    let undo = json!({
        "source": "gpx", "run": "run-1", "timestamps": [format!("{DAY}T09:02:00Z")]
    })
    .to_string();
    let deletions = [
        ("day", "DELETE", day.as_str(), ""),
        ("area", "POST", "/v1/points/delete-area", area.as_str()),
        ("undo", "POST", "/v1/points/delete-keys", undo.as_str()),
    ];
    for managed in [false, true] {
        for (what, method, path, body) in deletions {
            let case = format!("{what}, managed {managed}");
            let hub = Served::start(&format!("traces-{what}"), managed).await;
            // Keeps the log in place, as the phone's next request would.
            let reader = hub.db();
            reader
                .query_row("SELECT count(*) FROM points", [], |r| r.get::<_, i64>(0))
                .unwrap();
            let stored = hub
                .call(
                    "POST",
                    "/v1/ingest/overland",
                    &[("Trackex-Operation-Id", "input-1")],
                    &batch(),
                )
                .await;
            assert_eq!(stored.status, StatusCode::OK, "{case}: {}", stored.body);
            // A read builds the day's lines, whose text holds the position, and then a tile.
            let tracks = hub
                .call(
                    "GET",
                    &format!("/v1/tracks?period=day&at={DAY}&level=0"),
                    &[],
                    "",
                )
                .await;
            assert!(
                tracks.body.contains(&LAT.to_string()),
                "{case}: {}",
                tracks.body
            );
            let (x, y) = normalised(LAT, LON).unwrap();
            let side = f64::from(1u32 << 13);
            let tile = format!("/v1/tiles/13/{}/{}", (x * side) as u32, (y * side) as u32);
            let tile = hub.call("GET", &tile, &[], "").await;
            assert_eq!(tile.status, StatusCode::OK, "{case}: {}", tile.body);
            let before = traces(&hub);
            for form in ["latitude in", "latitude text in"] {
                assert!(
                    before.iter().any(|t| t.starts_with(form)),
                    "{case}: the test never had a {form} a file: {before:?}"
                );
            }

            let deleted = hub
                .call(
                    method,
                    path,
                    &[
                        ("Trackex-Operation-Id", "delete-1"),
                        ("Trackex-History-Revision", "1"),
                    ],
                    body,
                )
                .await;
            assert_eq!(deleted.status, StatusCode::OK, "{case}: {}", deleted.body);
            assert_eq!(traces(&hub), Vec::<String>::new(), "{case}");
            drop(reader);
        }
    }
}
