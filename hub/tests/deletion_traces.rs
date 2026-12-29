//! A deleted position cannot be read out of the database file or its write-ahead log, whichever
//! deletion removed it and whichever kind of hub ran it: neither the numbers of the stored point
//! nor their text in the built lines.
#![cfg(unix)]

mod both;

use axum::http::StatusCode;
use both::Served;
use hub::geo::tiles::normalised;
use serde_json::json;
use std::cell::Cell;
use std::io;
use std::path::Path;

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

type Read<'a> = dyn Fn(&Path) -> io::Result<Vec<u8>> + 'a;

/// The files and forms the position can still be read from. The database must be readable and only
/// the log may be absent, so a file that cannot be read never passes for a clean one.
/// `delete_api.rs` has the same rule.
fn traces(database: &Path, read: &Read<'_>) -> io::Result<Vec<String>> {
    let forms = [
        ("latitude", LAT.to_be_bytes().to_vec()),
        ("longitude", LON.to_be_bytes().to_vec()),
        ("latitude text", LAT.to_string().into_bytes()),
        ("longitude text", LON.to_string().into_bytes()),
    ];
    let mut found = Vec::new();
    for suffix in ["", "-wal"] {
        let mut path = database.as_os_str().to_owned();
        path.push(suffix);
        let bytes = match read(Path::new(&path)) {
            Ok(bytes) => bytes,
            Err(e) if suffix == "-wal" && e.kind() == io::ErrorKind::NotFound => Vec::new(),
            Err(e) => return Err(e),
        };
        for (what, form) in &forms {
            if bytes.windows(form.len()).any(|w| w == form.as_slice()) {
                found.push(format!("{what} in hub.sqlite{suffix}"));
            }
        }
    }
    Ok(found)
}

/// (name, method, path, body) of each kind of deletion.
fn deletions() -> [(&'static str, &'static str, String, String); 3] {
    let area = json!({"lat": LAT, "lon": LON, "radius_m": 10}).to_string();
    let undo = json!({
        "source": "gpx", "run": "run-1", "timestamps": [format!("{DAY}T09:02:00Z")]
    })
    .to_string();
    [
        ("day", "DELETE", format!("/v1/days/{DAY}"), String::new()),
        ("area", "POST", "/v1/points/delete-area".to_owned(), area),
        ("undo", "POST", "/v1/points/delete-keys".to_owned(), undo),
    ]
}

/// Stores the track, deletes the position and requires no trace of it; `Err` when a file the
/// check needs cannot be read.
async fn deletion_leaves_no_trace(
    tag: &str,
    managed: bool,
    (what, method, path, body): &(&str, &str, String, String),
    read: &Read<'_>,
) -> io::Result<()> {
    let case = format!("{what}, managed {managed}");
    let hub = Served::start(&format!("{tag}-{what}"), managed).await;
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
    let before = traces(&hub.database, read)?;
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
    assert_eq!(traces(&hub.database, read)?, Vec::<String>::new(), "{case}");
    drop(reader);
    Ok(())
}

#[tokio::test]
async fn no_deletion_leaves_the_position_in_the_database_or_its_log() {
    let read = |path: &Path| std::fs::read(path);
    for managed in [false, true] {
        for deletion in deletions() {
            deletion_leaves_no_trace("traces", managed, &deletion, &read)
                .await
                .unwrap();
        }
    }
}

/// Each check reads the database, then the log: read 1 is the database before the deletion and
/// read 4 the log after it.
#[tokio::test]
async fn an_unreadable_file_fails_every_deletion_check() {
    for managed in [false, true] {
        for deletion in deletions() {
            for failing in [1, 2, 3, 4] {
                let reads = Cell::new(0);
                let read = |path: &Path| {
                    reads.set(reads.get() + 1);
                    if reads.get() == failing {
                        Err(io::Error::from(io::ErrorKind::PermissionDenied))
                    } else {
                        std::fs::read(path)
                    }
                };
                let tag = format!("unreadable-{failing}");
                let error = deletion_leaves_no_trace(&tag, managed, &deletion, &read)
                    .await
                    .expect_err("an unreadable file passed");
                assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
                assert_eq!(reads.get(), failing);
            }
        }
    }
}
