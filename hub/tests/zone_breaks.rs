//! Interface 3 and 4 guarantees on zone and deletion breaks, against `fixtures/history/`:
//! no line at levels 0 to 3 joins the points either side of a break or enters a zone or
//! deleted circle (a crossing, a chord whose endpoints lie outside a zone, overlapping zones, a
//! track that starts inside a zone and the detour around the deleted circle), also after new
//! points rebuild the day; the day totals and tracks match the hand-computed fixtures; an
//! unchanged request is 304; overlapping phone and health points draw only the phone line.
//! Delete-area cases: raw tracks through, across, around and out of a circle deleted on the hub
//! never draw a line into it at any level, also after a later ingest rebuilds the day.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::gaps::DeletedGaps;
use hub::geo::segments::{displayed, segments};
use hub::geo::{TOLERANCES_M, edge_circle_gap, simplify::simplify};
use hub::store::points::{Event, NewPoint, Source};
use std::cell::Cell;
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

thread_local! {
    /// (tracks, day detail) reads of this test; each test runs on a thread of its own.
    static READS: Cell<(usize, usize)> = const { Cell::new((0, 0)) };
}

async fn tracks_reply(hub: &Hub, day: &str, level: u8) -> Reply {
    READS.set((READS.get().0 + 1, READS.get().1));
    hub.get(&format!("/v1/tracks?period=day&at={day}&level={level}"))
        .await
}

async fn detail(hub: &Hub, day: &str) -> Vec<Point> {
    READS.set((READS.get().0, READS.get().1 + 1));
    hub.get(&format!("/v1/days/{day}"))
        .await
        .json::<Detail>()
        .points
}

/// What [`assert_guarantees`] read, for further checks of the same stored state.
struct Checked {
    points: Vec<Point>,
    /// Levels 0 to 3.
    levels: Vec<Tracks>,
    level3_tag: String,
}

impl Checked {
    /// Lines over all levels.
    fn lines(&self) -> usize {
        self.levels
            .iter()
            .flat_map(|t| &t.features)
            .map(|f| f.geometry.coordinates.len())
            .sum()
    }
}

/// Every level of `day` avoids every circle and never joins across a break.
async fn assert_guarantees(hub: &Hub, day: &str, circles: &[Circle], what: &str) -> Checked {
    let points = detail(hub, day).await;
    let mut levels = Vec::new();
    let mut level3_tag = None;
    for level in 0..4 {
        let reply = tracks_reply(hub, day, level).await;
        let t: Tracks = reply.json();
        for c in circles {
            assert_no_line_enters(&t, c, what);
        }
        assert_no_join_across_breaks(&t, &points, what);
        levels.push(t);
        level3_tag = reply.etag;
    }
    Checked {
        points,
        levels,
        level3_tag: level3_tag.expect("a final reply has a tag"),
    }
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

    // Zone Z crossing and the detour around deleted circle D, at every level.
    let circles = [zone_z(), circle_d()];
    let first = assert_guarantees(&hub, DAY, &circles, "fixture day").await;
    assert_eq!(first.points, points);

    // Tracks at levels 0 and 3.
    assert_tracks_match(&first.levels[0], &fixture("tracks--zone-day-level0.json"));
    assert_tracks_match(&first.levels[3], &fixture("tracks--zone-day-level3.json"));

    // Overlapping phone and health points: only the phone line is drawn.
    let health: Vec<&Point> = points.iter().filter(|p| p.source == "health").collect();
    assert_eq!(health.len(), 3);
    for (level, t) in first.levels.iter().enumerate() {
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
        first.points.iter().filter(|p| p.source == "health").count(),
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
    let before = &first.levels[3];
    assert_keep_drawn(before, "before the rebuild");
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
    let rebuilt = assert_guarantees(&hub, DAY, &circles, "fixture day after a rebuild").await;
    assert_ne!(
        rebuilt.level3_tag, first.level3_tag,
        "the day was not rebuilt"
    );
    assert_eq!(rebuilt.points.len(), points.len() + trip.len());
    let after = &rebuilt.levels[3];
    assert_eq!(
        after.features[0].geometry.coordinates.len(),
        before.features[0].geometry.coordinates.len() + 1,
        "the later trip is one new line"
    );
    assert_keep_drawn(after, "after the rebuild");
    // One read of each level and of the detail for each of the two stored states.
    assert_eq!(READS.get(), (8, 2));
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
    let d = circle_d();
    let points = fixture_points();
    let day: Vec<NewPoint> = points
        .iter()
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
            source: match p.source.as_str() {
                "phone" => Source::Phone,
                "health" => Source::Health,
                other => panic!("unexpected source {other}"),
            },
            event: p.event.as_deref().map(|e| match e {
                "arrived" => Event::Arrived,
                "left" => Event::Left,
                other => panic!("unexpected event {other}"),
            }),
            synthetic: p.synthetic,
            break_before: p.break_before,
            keep: p.keep,
            import_run: None,
        })
        .collect();
    // Segment C as production cuts it: the `left` marker is no vertex, so it starts at the next
    // point and ends with the detour around D.
    let left = day
        .iter()
        .position(|p| matches!(p.event, Some(Event::Left)))
        .unwrap();
    let seg = segments(&day, &displayed(&day), &DeletedGaps::default())
        .into_iter()
        .find(|seg| seg[0] > left)
        .unwrap();
    assert_eq!((seg[0], seg.len()), (left + 1, 20));
    assert_eq!(seg.iter().filter(|&&i| day[i].keep).count(), 5);
    // The least distance of the drawn edges from the rim of D, negative inside it.
    let nearest = |points: &[NewPoint], kept: &[usize]| {
        kept.windows(2)
            .map(|w| {
                let (a, b) = (&points[w[0]], &points[w[1]]);
                edge_circle_gap((a.lat, a.lon), (b.lat, b.lon), (d.lat, d.lon), d.radius_m)
            })
            .fold(f64::INFINITY, f64::min)
    };
    // Every raw edge avoids D.
    assert!(nearest(&day, &seg) >= -0.1);
    // With the flags, no level enters D; without them, level 3 draws a chord 20 m into it.
    for tol in TOLERANCES_M {
        assert!(nearest(&day, &simplify(&day, &seg, tol)) >= -0.1);
    }
    let unconstrained: Vec<NewPoint> = day
        .iter()
        .cloned()
        .map(|mut p| {
            p.keep = false;
            p
        })
        .collect();
    let entry = nearest(
        &unconstrained,
        &simplify(&unconstrained, &seg, TOLERANCES_M[3]),
    );
    assert!((-21.0..=-19.0).contains(&entry), "{entry}");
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
        let filtered = synthetic_zone_cut(raw, zones);
        assert!(filtered.iter().any(|p| p.break_before), "{what}: no break");
        // The track starting inside Z has no point before its first rim point.
        if *what == "starts inside a zone" {
            assert!(filtered[0].synthetic && filtered[0].break_before);
        }
        let features: Vec<String> = filtered.iter().map(|p| feature(p, "phone-1")).collect();
        hub.ingest(&features).await;
        // Each ingest rebuilds the day: earlier scenarios keep their guarantees too.
        let checked = assert_guarantees(&hub, DAY, &all, what).await;
        let lines = checked.lines();
        assert!(
            lines > previous_lines,
            "{what}: the rebuilt day has no new line"
        );
        previous_lines = lines;
        let tag = checked.level3_tag;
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

// ------------------------------------------------------------------ delete-area cases

/// `POST /v1/points/delete-area` for `c`; returns the reply body.
async fn delete_area(hub: &Hub, c: &Circle) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let body = format!(
        r#"{{"lat":{},"lon":{},"radius_m":{}}}"#,
        c.lat, c.lon, c.radius_m
    );
    let mut stream = tokio::net::TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "POST /v1/points/delete-area HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nContent-Type: application/json\r\n\
         Authorization: Bearer {}\r\n\r\n",
        body.len(),
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body.as_bytes()).await.unwrap();
    let mut raw = String::new();
    stream.read_to_string(&mut raw).await.unwrap();
    assert!(raw.starts_with("HTTP/1.1 200"), "{raw}");
    raw.split_once("\r\n\r\n").unwrap().1.to_owned()
}

/// Local metres east and north of a circle's centre.
type Track = Vec<(f64, f64)>;

/// A raw phone track (no flags) through the local metres `xy` around `c`, one point every 20 s.
fn raw_track(c: &Circle, t0: i64, xy: &[(f64, f64)]) -> Vec<Point> {
    xy.iter()
        .enumerate()
        .map(|(i, &(x, y))| {
            let (lat, lon) = unproject(c.lat, c.lon, x, y);
            phone_point(t0 + i as i64 * 20_000, lat, lon)
        })
        .collect()
}

#[tokio::test]
async fn deleted_circles_are_never_entered_also_after_a_rebuild() {
    let hub = Hub::start("delete-area").await;
    let z = zone_z();
    let circle = |dy: f64, radius_m: f64| Circle {
        radius_m,
        ..zone_z_north(dy)
    };
    let base = T0 - 3 * 3_600_000;
    let steps = |from: f64, to: f64, step: f64, y: f64| -> Vec<(f64, f64)> {
        let n = ((to - from) / step).round() as i64;
        (0..=n).map(|i| (from + i as f64 * step, y)).collect()
    };
    // A detour that bends round the circle at 20 m from its rim: its raw edges stay outside,
    // but a level 3 chord from either end to the apex would cut through it without keep.
    let detour: Vec<(f64, f64)> = steps(-600.0, -150.0, 50.0, 0.0)
        .into_iter()
        .chain((-6..=6).map(|i| {
            let a = std::f64::consts::PI * (1.0 - (f64::from(i) + 6.0) / 12.0);
            (120.0 * a.cos(), 120.0 * a.sin())
        }))
        .chain(steps(150.0, 600.0, 50.0, 0.0))
        .collect();
    let scenarios: Vec<(&str, Circle, Track)> = vec![
        (
            "through the circle",
            circle(10_000.0, 150.0),
            steps(-1000.0, 1000.0, 50.0, 10.0),
        ),
        (
            "raw edge across, no point inside",
            circle(12_000.0, 150.0),
            steps(-675.0, 675.0, 450.0, -30.0),
        ),
        ("detour round the circle", circle(14_000.0, 100.0), detour),
        (
            "starts inside the circle",
            circle(16_000.0, 150.0),
            steps(-100.0, 1400.0, 50.0, 0.0),
        ),
    ];
    // Every track is drawn first; the deletions follow, one per circle.
    for (k, (_, c, xy)) in scenarios.iter().enumerate() {
        let raw = raw_track(c, base + k as i64 * 1_800_000, xy);
        let features: Vec<String> = raw.iter().map(|p| feature(p, "phone-1")).collect();
        hub.ingest(&features).await;
    }
    let mut deleted: Vec<Circle> = Vec::new();
    let mut previous_tag: Option<String> = None;
    for (what, c, _) in &scenarios {
        let reply = delete_area(&hub, c).await;
        assert!(reply.starts_with(r#"{"deleted":"#), "{what}: {reply}");
        deleted.push(*c);
        let checked = assert_guarantees(&hub, DAY, &deleted, what).await;
        let points = &checked.points;
        assert!(
            points.iter().all(|p| edge_circle_gap(
                (p.lat, p.lon),
                (p.lat, p.lon),
                (c.lat, c.lon),
                c.radius_m
            ) >= 0.0),
            "{what}: a point is still inside"
        );
        assert!(points.iter().any(|p| p.break_before), "{what}: no break");
        let tag = checked.level3_tag.clone();
        assert_ne!(Some(&tag), previous_tag.as_ref(), "{what}: not rebuilt");
        previous_tag = Some(tag);
    }
    // The detour kept its shape through keep points; without them level 3 would enter.
    let d = scenarios[2].1;
    let stored: Vec<NewPoint> = detail(&hub, DAY)
        .await
        .iter()
        .filter(|p| {
            let (lat0, lon0) = unproject(d.lat, d.lon, 0.0, 0.0);
            (p.lat - lat0).abs() < 0.01 && (p.lon - lon0).abs() < 0.02
        })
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
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        })
        .collect();
    let idx: Vec<usize> = (0..stored.len()).collect();
    let enters = simplify(&stored, &idx, TOLERANCES_M[3])
        .windows(2)
        .any(|w| {
            let (a, b) = (&stored[w[0]], &stored[w[1]]);
            edge_circle_gap((a.lat, a.lon), (b.lat, b.lon), (d.lat, d.lon), d.radius_m) < -0.1
        });
    assert!(enters, "the detour case does not exercise keep");

    // A later trip elsewhere on the same day rebuilds it; no level enters any deleted circle.
    let trip: Vec<String> = (0..10)
        .map(|i| {
            let (lat, lon) = unproject(z.lat, z.lon, i as f64 * 70.0, 20_000.0);
            feature(
                &phone_point(T0 + 7 * 3_600_000 + i * 20_000, lat, lon),
                "phone-1",
            )
        })
        .collect();
    hub.ingest(&trip).await;
    let rebuilt = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level=3"))
        .await;
    assert_ne!(rebuilt.etag, previous_tag, "the day was not rebuilt");
    assert_guarantees(&hub, DAY, &deleted, "after a later ingest").await;
}
