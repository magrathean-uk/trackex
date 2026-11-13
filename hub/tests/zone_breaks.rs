//! Interface 3 and 4 guarantees on zone and deletion breaks, against `fixtures/history/`:
//! no line at levels 0 to 3 joins the points either side of a break or enters a zone or
//! deleted circle (a crossing, a chord whose endpoints lie outside a zone, overlapping zones, a
//! track that starts inside a zone and the detour around the deleted circle), also after new
//! points rebuild the day; the day totals and tracks match the hand-computed fixtures; an
//! unchanged request is 304; overlapping phone and health points draw only the phone line.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::{TOLERANCES_M, edge_circle_gap, simplify::simplify};
use hub::store::points::{NewPoint, Source};
use synth::*;

const DAY: &str = "2026-06-14";

fn zone_z() -> Circle {
    axum::Json::<Zones>::from_bytes(history_fixture("zones--zone-day.json").as_bytes())
        .unwrap()
        .0
        .zones[0]
}

fn circle_d() -> Circle {
    axum::Json::<Circle>::from_bytes(history_fixture("delete-area--detour-circle.json").as_bytes())
        .unwrap()
        .0
}

fn fixture<T: for<'de> serde::Deserialize<'de>>(name: &str) -> T {
    axum::Json::<T>::from_bytes(history_fixture(name).as_bytes())
        .unwrap()
        .0
}

/// The stored state of the hand-computed day after the deletion of circle D, as day detail.
fn fixture_points() -> Vec<Point> {
    fixture::<Detail>("day-detail--zone-day.json").points
}

async fn tracks(hub: &Hub, day: &str, level: u8) -> Tracks {
    hub.get(&format!("/v1/tracks?period=day&at={day}&level={level}"))
        .await
        .json()
}

async fn detail(hub: &Hub, day: &str) -> Vec<Point> {
    hub.get(&format!("/v1/days/{day}"))
        .await
        .json::<Detail>()
        .points
}

/// Every level of `day` avoids every circle and never joins across a break.
async fn assert_guarantees(hub: &Hub, day: &str, circles: &[Circle], what: &str) -> usize {
    let points = detail(hub, day).await;
    let mut lines = 0;
    for level in 0..4 {
        let t = tracks(hub, day, level).await;
        for c in circles {
            assert_no_line_enters(&t, c, what);
        }
        assert_no_join_across_breaks(&t, &points, what);
        lines += t
            .features
            .iter()
            .map(|f| f.geometry.coordinates.len())
            .sum::<usize>();
    }
    lines
}

fn assert_close(a: f64, b: f64, eps: f64, what: &str) {
    assert!((a - b).abs() <= eps, "{what}: {a} != {b}");
}

fn assert_tracks_match(got: &Tracks, want: &Tracks) {
    assert_eq!(
        (&got.kind, &got.period, &got.at, got.level),
        (&want.kind, &want.period, &want.at, want.level)
    );
    assert_eq!(got.cursor, want.cursor);
    assert_eq!(got.features.len(), want.features.len());
    for (g, w) in got.features.iter().zip(&want.features) {
        assert_eq!(g.properties, w.properties);
        assert_eq!(g.geometry.kind, w.geometry.kind);
        assert_eq!(g.geometry.coordinates.len(), w.geometry.coordinates.len());
        for (gl, wl) in g.geometry.coordinates.iter().zip(&w.geometry.coordinates) {
            assert_eq!(gl.len(), wl.len(), "line {gl:?} != {wl:?}");
            for (gv, wv) in gl.iter().zip(wl) {
                assert_close(gv[0], wv[0], 1e-9, "lon");
                assert_close(gv[1], wv[1], 1e-9, "lat");
            }
        }
    }
}

#[tokio::test]
async fn hand_computed_day_matches_the_fixtures_and_keeps_the_guarantees() {
    let hub = Hub::start("fixture-day").await;
    let points = fixture_points();
    let features: Vec<String> = points.iter().map(|p| feature(p, "fixture-phone")).collect();
    hub.ingest(&features).await;

    // Day totals and detail.
    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    let want: Days = fixture("days--zone-day.json");
    assert_eq!(days.days.len(), 1);
    let (g, w) = (&days.days[0], &want.days[0]);
    assert_eq!(
        (&g.date, g.duration_s, g.point_count),
        (&w.date, w.duration_s, w.point_count)
    );
    assert_close(g.distance_m, w.distance_m, 0.1, "distance_m");
    assert_eq!(g.max_speed_mps, w.max_speed_mps);
    assert_eq!(days.cursor, None);
    assert_eq!(detail(&hub, DAY).await, points);

    // Tracks at levels 0 and 3.
    assert_tracks_match(
        &tracks(&hub, DAY, 0).await,
        &fixture("tracks--zone-day-level0.json"),
    );
    assert_tracks_match(
        &tracks(&hub, DAY, 3).await,
        &fixture("tracks--zone-day-level3.json"),
    );

    // Zone Z crossing and the detour around deleted circle D, at every level.
    let circles = [zone_z(), circle_d()];
    assert_guarantees(&hub, DAY, &circles, "fixture day").await;

    // Overlapping phone and health points: only the phone line is drawn.
    let health: Vec<&Point> = points.iter().filter(|p| p.source == "health").collect();
    assert_eq!(health.len(), 3);
    for level in 0..4 {
        let t = tracks(&hub, DAY, level).await;
        for f in &t.features {
            assert!(f.properties.lines.iter().all(|l| l.source == "phone"));
            for v in f.geometry.coordinates.iter().flatten() {
                assert!(
                    !health.iter().any(|h| h.lon == v[0] && h.lat == v[1]),
                    "a health vertex is drawn at level {level}"
                );
            }
        }
    }
    // The raw health points stay stored and listed.
    assert_eq!(
        detail(&hub, DAY)
            .await
            .iter()
            .filter(|p| p.source == "health")
            .count(),
        3
    );

    // A later trip rebuilds the day: the detour around D keeps its guarantees and level 3 still
    // draws the five keep vertices of segment C.
    let keep = segment_c_keep_points(&points);
    assert_eq!(keep.len(), 5);
    let assert_keep_drawn = |t: &Tracks, what: &str| {
        let vertices: Vec<&[f64; 2]> = t
            .features
            .iter()
            .flat_map(|f| f.geometry.coordinates.iter().flatten())
            .collect();
        for k in &keep {
            assert!(
                vertices.iter().any(|v| v[0] == k.lon && v[1] == k.lat),
                "{what}: keep vertex {k:?} is not drawn at level 3"
            );
        }
    };
    let before = tracks(&hub, DAY, 3).await;
    assert_keep_drawn(&before, "before the rebuild");
    let tag = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level=3"))
        .await
        .etag
        .unwrap();
    // 18:00Z and later, after the fixture's last point.
    let trip: Vec<String> = (0..10)
        .map(|i| {
            let p = phone_point(
                T0 + 7 * 3_600_000 + i * 20_000,
                50.01,
                10.0 + i as f64 * 0.001,
            );
            feature(&p, "fixture-phone")
        })
        .collect();
    hub.ingest(&trip).await;
    let rebuilt = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level=3"))
        .await;
    assert_ne!(rebuilt.etag.as_ref(), Some(&tag), "the day was not rebuilt");
    assert_eq!(detail(&hub, DAY).await.len(), points.len() + trip.len());
    assert_guarantees(&hub, DAY, &circles, "fixture day after a rebuild").await;
    let after = tracks(&hub, DAY, 3).await;
    assert_eq!(
        after.features[0].geometry.coordinates.len(),
        before.features[0].geometry.coordinates.len() + 1,
        "the later trip is one new line"
    );
    assert_keep_drawn(&after, "after the rebuild");
}

/// The keep points of segment C: the phone points from the `left` point to the end of the
/// detour around deleted circle D.
fn segment_c_keep_points(points: &[Point]) -> Vec<Point> {
    let start = points
        .iter()
        .position(|p| p.event.as_deref() == Some("left"))
        .unwrap();
    points[start..]
        .iter()
        .filter(|p| p.source == "phone")
        .take(21)
        .filter(|p| p.keep)
        .cloned()
        .collect()
}

#[test]
fn detour_chord_would_cross_the_deleted_circle_without_keep() {
    // Segment C of the fixture: from the `left` point to the end of the detour around D.
    let d = circle_d();
    let points = fixture_points();
    let start = points
        .iter()
        .position(|p| p.event.as_deref() == Some("left"))
        .unwrap();
    let seg: Vec<NewPoint> = points[start..]
        .iter()
        .filter(|p| p.source == "phone")
        .take(21)
        .map(|p| NewPoint {
            device_id: "d".into(),
            ts_ms: ts_ms(p),
            utc_offset_min: p.utc_offset_min,
            lat: p.lat,
            lon: p.lon,
            altitude: p.altitude,
            horizontal_accuracy: p.horizontal_accuracy,
            speed: p.speed,
            course: p.course,
            source: Source::Phone,
            event: None,
            synthetic: p.synthetic,
            break_before: false,
            keep: p.keep,
        })
        .collect();
    assert_eq!(seg.iter().filter(|p| p.keep).count(), 5);
    let idx: Vec<usize> = (0..seg.len()).collect();
    let enters = |kept: &[usize]| {
        kept.windows(2).any(|w| {
            let (a, b) = (&seg[w[0]], &seg[w[1]]);
            edge_circle_gap((a.lat, a.lon), (b.lat, b.lon), (d.lat, d.lon), d.radius_m) < -0.1
        })
    };
    // Every raw edge avoids D.
    assert!(!enters(&idx));
    // With the flags, no level enters D; without them, level 3 draws a chord through it.
    for tol in TOLERANCES_M {
        assert!(!enters(&simplify(&seg, &idx, tol)));
    }
    let unconstrained: Vec<NewPoint> = seg
        .iter()
        .cloned()
        .map(|mut p| {
            p.keep = false;
            p
        })
        .collect();
    assert!(enters(&simplify(&unconstrained, &idx, TOLERANCES_M[3])));
}

/// Zone Z moved `dy` metres north.
fn zone_z_north(dy: f64) -> Circle {
    let z = zone_z();
    let (lat, lon) = unproject(z.lat, z.lon, 0.0, dy);
    Circle { lat, lon, ..z }
}

/// A straight eastbound phone track `dy` metres north of `z`'s centre, one point every `step_m`
/// metres and 20 s, from `start_m` to `end_m` east of the centre.
fn straight_track(
    z: &Circle,
    t0: i64,
    dy: f64,
    start_m: f64,
    end_m: f64,
    step_m: f64,
) -> Vec<Point> {
    let n = ((end_m - start_m) / step_m).round() as i64;
    (0..=n)
        .map(|i| {
            let (lat, lon) = unproject(z.lat, z.lon, start_m + i as f64 * step_m, dy);
            phone_point(t0 + i * 20_000, lat, lon)
        })
        .collect()
}

#[tokio::test]
async fn constructed_zone_tracks_never_cross_or_join_and_survive_rebuilds() {
    let hub = Hub::start("zones").await;
    // Each scenario lies 2 km north of the previous one, so no track meets another's zones.
    let z = zone_z();
    let z1 = zone_z_north(2000.0);
    let z2 = zone_z_north(4000.0);
    let (lat2, lon2) = unproject(z2.lat, z2.lon, 200.0, 40.0);
    let overlap = Circle {
        lat: lat2,
        lon: lon2,
        radius_m: 120.0,
    };
    let z3 = zone_z_north(6000.0);
    // 2026-06-14T08:00:00Z and later, local day 2026-06-14 at +01:00.
    let base = T0 - 3 * 3_600_000;
    let scenarios: Vec<(&str, Vec<Point>, Vec<Circle>)> = vec![
        (
            "crossing",
            straight_track(&z, base, 10.0, -1000.0, 1000.0, 50.0),
            vec![z],
        ),
        (
            "chord with endpoints outside",
            straight_track(&z1, base + 1_800_000, -30.0, -675.0, 675.0, 450.0),
            vec![z1],
        ),
        (
            "overlapping zones",
            straight_track(&z2, base + 3_600_000, 20.0, -800.0, 1200.0, 40.0),
            vec![z2, overlap],
        ),
        (
            "starts inside a zone",
            straight_track(&z3, base + 5_400_000, 0.0, -45.0, 1455.0, 50.0),
            vec![z3],
        ),
    ];
    let all: Vec<Circle> = vec![z, z1, z2, overlap, z3];
    let mut previous_lines = 0;
    let mut previous_tag: Option<String> = None;
    for (what, raw, zones) in &scenarios {
        let filtered = zone_filter(raw, zones);
        assert!(filtered.iter().any(|p| p.break_before), "{what}: no break");
        // The track starting inside Z has no point before its first rim point.
        if *what == "starts inside a zone" {
            assert!(filtered[0].synthetic && filtered[0].break_before);
        }
        let features: Vec<String> = filtered.iter().map(|p| feature(p, "phone-1")).collect();
        hub.ingest(&features).await;
        // Each ingest rebuilds the day: earlier scenarios keep their guarantees too.
        let lines = assert_guarantees(&hub, DAY, &all, what).await;
        assert!(
            lines > previous_lines,
            "{what}: the rebuilt day has no new line"
        );
        previous_lines = lines;
        let tag = hub
            .get(&format!("/v1/tracks?period=day&at={DAY}&level=3"))
            .await
            .etag
            .unwrap();
        assert_ne!(Some(&tag), previous_tag.as_ref(), "{what}: unchanged tag");
        previous_tag = Some(tag);
    }
}

#[tokio::test]
async fn unchanged_requests_return_304_and_changed_ones_200() {
    let hub = Hub::start("etag").await;
    let features: Vec<String> = fixture_points()
        .iter()
        .map(|p| feature(p, "fixture-phone"))
        .collect();
    hub.ingest(&features).await;
    let paths = [
        format!("/v1/days?from={DAY}&to={DAY}"),
        format!("/v1/days/{DAY}"),
        format!("/v1/tracks?period=day&at={DAY}&level=2"),
    ];
    let mut tags = Vec::new();
    for path in &paths {
        let first = hub.get(path).await;
        assert_eq!(first.status, 200, "{}", first.body);
        let tag = first.etag.clone().unwrap();
        assert!(tag.starts_with('"') && tag.ends_with('"'));
        let again = hub.get_with(path, &[("If-None-Match", &tag)]).await;
        assert_eq!(again.status, 304, "{path}");
        assert_eq!(again.body, "");
        assert_eq!(again.etag.as_ref(), Some(&tag));
        let other = hub.get_with(path, &[("If-None-Match", "\"other\"")]).await;
        assert_eq!(other.status, 200);
        assert_eq!(other.body, first.body);
        tags.push(tag);
    }
    // A new point changes every reply, so the old tags give 200.
    // 18:00Z, after the fixture's last point.
    let extra = phone_point(T0 + 7 * 3_600_000, 50.01, 10.0);
    hub.ingest(&[feature(&extra, "fixture-phone"), {
        let mut p = phone_point(T0 + 7 * 3_600_000 + 20_000, 50.01, 10.001);
        p.speed = 6.0;
        feature(&p, "fixture-phone")
    }])
    .await;
    for (path, tag) in paths.iter().zip(&tags) {
        let reply = hub.get_with(path, &[("If-None-Match", tag)]).await;
        assert_eq!(reply.status, 200, "{path}");
        assert_ne!(reply.etag.as_ref(), Some(tag));
    }
}
