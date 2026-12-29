//! The phone's stored output for the shared zone fixtures (`fixtures/geometry/valid/zone-filter--cases.json`,
//! `docs/api/zone-fixtures.md`) after the hub has stored it and rebuilt the day. The phone's side
//! of the same file is `SharedZoneFilterTests.swift`. The hub filters no zones, so no filter runs
//! here.

#[path = "support/synth.rs"]
mod synth;

use serde::Deserialize;
use synth::*;

const DAY: &str = "2026-06-14";

#[derive(Deserialize)]
struct Fixture {
    start_ms: i64,
    centre: Centre,
    point: Readings,
    cases: Vec<Case>,
}

#[derive(Deserialize)]
struct Centre {
    lat: f64,
    lon: f64,
}

#[derive(Deserialize)]
struct Readings {
    utc_offset_min: i32,
    altitude: f64,
    horizontal_accuracy: f64,
    speed: f64,
    course: f64,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    radii_m: Vec<f64>,
    stored: Vec<Stored>,
    lines: usize,
}

#[derive(Deserialize)]
struct Stored {
    ms: i64,
    east_m: f64,
    synthetic: bool,
    break_before: bool,
    keep: bool,
}

fn fixture() -> Fixture {
    let text =
        std::fs::read(repo_root().join("fixtures/geometry/valid/zone-filter--cases.json")).unwrap();
    axum::Json::<Fixture>::from_bytes(&text).unwrap().0
}

impl Fixture {
    fn stored_point(&self, s: &Stored) -> Point {
        let (lat, lon) = unproject(self.centre.lat, self.centre.lon, s.east_m, 0.0);
        Point {
            utc_offset_min: self.point.utc_offset_min,
            altitude: Some(self.point.altitude),
            horizontal_accuracy: self.point.horizontal_accuracy,
            speed: self.point.speed,
            course: self.point.course,
            synthetic: s.synthetic,
            break_before: s.break_before,
            keep: s.keep,
            ..phone_point(self.start_ms + s.ms, lat, lon)
        }
    }
}

#[tokio::test]
async fn shared_zone_fixtures_keep_their_points_and_flags_after_a_rebuild() {
    let fixture = fixture();
    let names: Vec<&str> = fixture.cases.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(
        names,
        [
            "duplicate circles",
            "broken incoming edge",
            "shared timestamps"
        ]
    );
    for case in &fixture.cases {
        let name = case.name.as_str();
        let mut expected: Vec<Point> = case
            .stored
            .iter()
            .map(|s| fixture.stored_point(s))
            .collect();

        let hub = Hub::start("zone-fixtures").await;
        let features: Vec<String> = expected.iter().map(|p| feature(p, "phone-1")).collect();
        hub.ingest(&features).await;
        hub.warm();
        // A later point on the same day drops its geometry.
        let later = phone_point(T0, fixture.centre.lat + 0.1, fixture.centre.lon);
        hub.ingest(&[feature(&later, "phone-1")]).await;
        hub.warm();

        let stored = hub
            .get(&format!("/v1/days/{DAY}"))
            .await
            .json::<Detail>()
            .points;
        expected.push(later);
        assert_eq!(stored, expected, "{name}");
        for level in 0..4 {
            let t: Tracks = hub
                .get(&format!("/v1/tracks?period=day&at={DAY}&level={level}"))
                .await
                .json();
            let lines: usize = t
                .features
                .iter()
                .map(|f| f.geometry.coordinates.len())
                .sum();
            assert_eq!(lines, case.lines, "{name}: level {level}");
            for &radius_m in &case.radii_m {
                let zone = Circle {
                    lat: fixture.centre.lat,
                    lon: fixture.centre.lon,
                    radius_m,
                };
                assert_no_line_enters(&t, &zone, name);
            }
            assert_no_join_across_breaks(&t, &stored, name);
        }
    }
}
