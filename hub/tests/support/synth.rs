//! Test support for the history API: a hub on a fresh database with one paired device, raw
//! HTTP over TCP, reply parsing, the phone's zone filter for constructed tracks with its expected
//! fixtures, line checks and a synthetic history.
#![allow(dead_code)]

use std::net::SocketAddr;
use std::path::{Path, PathBuf};

use hub::api::ApiState;
use hub::auth::token;
use hub::geo::day::{build_levels, next_cold, write_built};
use hub::geo::{EARTH_RADIUS_M, KEEP_MARGIN_M, edge_circle_gap, format_utc_ms, project};
use hub::store::{Store, invitations};
use rusqlite::Connection;
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// 2026-06-14T11:00:00Z, the hub clock in tests.
pub const T0: i64 = 1_781_434_800_000;

pub fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .to_owned()
}

pub fn history_fixture(name: &str) -> String {
    std::fs::read_to_string(repo_root().join("fixtures/history/valid").join(name)).unwrap()
}

pub struct Hub {
    pub dir: PathBuf,
    pub addr: SocketAddr,
    pub bearer: String,
    server: tokio::task::JoinHandle<()>,
}

pub struct Reply {
    pub status: u16,
    pub etag: Option<String>,
    pub body: String,
}

impl Reply {
    pub fn json<T: for<'de> Deserialize<'de>>(&self) -> T {
        assert_eq!(self.status, 200, "{}", self.body);
        axum::Json::<T>::from_bytes(self.body.as_bytes())
            .unwrap_or_else(|e| panic!("{e}: {}", self.body))
            .0
    }

    pub fn assert_error(&self, status: u16, code: &str) {
        assert_eq!(self.status, status, "{}", self.body);
        assert!(
            self.body
                .starts_with(&format!(r#"{{"error":{{"code":"{code}","message":""#)),
            "{}",
            self.body
        );
    }
}

impl Hub {
    /// A hub on a fresh database with one paired device and no background warmer: tests warm
    /// the day geometry with [`Hub::warm`].
    pub async fn start(tag: &str) -> Self {
        Self::start_with(tag, false).await
    }

    /// [`Hub::start`], with the background day geometry warmer when `warmer`.
    pub async fn start_with(tag: &str, warmer: bool) -> Self {
        let dir =
            std::env::temp_dir().join(format!("trackex-history-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("hub.sqlite");
        drop(Store::open(&db).unwrap());
        let clock = std::sync::Arc::new(|| T0);
        let state = if warmer {
            ApiState::with_clock_and_warmer(db.clone(), clock)
        } else {
            ApiState::with_clock(db.clone(), clock)
        };
        let app = hub::cli::app_with(state, db);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        let mut hub = Self {
            dir,
            addr,
            bearer: String::new(),
            server,
        };
        let code = token::new_secret();
        invitations::insert_invitation(
            &hub.db(),
            &token::sha256(code.as_bytes()),
            T0,
            T0 + 3_600_000,
        )
        .unwrap();
        let body = format!(r#"{{"code":"{code}","device_name":"history"}}"#);
        let reply = hub
            .request("POST", "/v1/pair", false, &[], body.as_bytes())
            .await;
        assert_eq!(reply.status, 200, "{}", reply.body);
        let key = "\"token\":\"";
        let start = reply.body.find(key).unwrap() + key.len();
        let end = reply.body[start..].find('"').unwrap() + start;
        hub.bearer = reply.body[start..end].to_owned();
        hub
    }

    pub fn db(&self) -> Connection {
        Connection::open(self.dir.join("hub.sqlite")).unwrap()
    }

    /// Builds the geometry of every cold day now, with the steps the background warmer takes.
    pub fn warm(&self) {
        let db = self.db();
        db.busy_timeout(std::time::Duration::from_secs(5)).unwrap();
        let mut before: Option<String> = None;
        while let Some(next) = next_cold(&db, None, before.as_deref()).unwrap() {
            let read = next.read.expect("a cold day can be read");
            assert!(write_built(&db, &build_levels(read)).unwrap());
            before = Some(next.day);
        }
    }

    pub async fn get(&self, path: &str) -> Reply {
        self.request("GET", path, true, &[], b"").await
    }

    pub async fn get_with(&self, path: &str, headers: &[(&str, &str)]) -> Reply {
        self.request("GET", path, true, headers, b"").await
    }

    pub async fn get_without_bearer(&self, path: &str) -> Reply {
        self.request("GET", path, false, &[], b"").await
    }

    /// Ingests `features` (Overland Feature JSON) in batches of 1000.
    pub async fn ingest(&self, features: &[String]) {
        for chunk in features.chunks(1000) {
            let body = format!(r#"{{"locations":[{}]}}"#, chunk.join(","));
            let reply = self
                .request("POST", "/v1/ingest/overland", true, &[], body.as_bytes())
                .await;
            assert_eq!(reply.status, 200, "{}", reply.body);
        }
    }

    async fn request(
        &self,
        method: &str,
        path: &str,
        bearer: bool,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> Reply {
        let mut stream = TcpStream::connect(self.addr).await.unwrap();
        let mut head = format!(
            "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
             Content-Length: {}\r\n",
            body.len()
        );
        if !body.is_empty() {
            head.push_str("Content-Type: application/json\r\n");
        }
        if bearer {
            head.push_str(&format!("Authorization: Bearer {}\r\n", self.bearer));
        }
        for (k, v) in headers {
            head.push_str(&format!("{k}: {v}\r\n"));
        }
        head.push_str("\r\n");
        stream.write_all(head.as_bytes()).await.unwrap();
        stream.write_all(body).await.unwrap();
        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).await.unwrap();
        let raw = String::from_utf8(raw).unwrap();
        let status = raw[9..12].parse().unwrap();
        let (head, body) = raw.split_once("\r\n\r\n").unwrap();
        let etag = head.lines().find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case("etag").then(|| v.trim().to_owned())
        });
        Reply {
            status,
            etag,
            body: body.to_owned(),
        }
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.server.abort();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

// ------------------------------------------------------------------ reply shapes

#[derive(Debug, Deserialize, PartialEq)]
pub struct Days {
    pub days: Vec<DayEntry>,
    pub cursor: Option<String>,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct DayEntry {
    pub date: String,
    pub distance_m: f64,
    pub duration_s: i64,
    pub max_speed_mps: Option<f64>,
    pub point_count: u64,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct Detail {
    pub date: String,
    pub points: Vec<Point>,
    pub cursor: Option<String>,
}

#[derive(Clone, Debug, Deserialize, PartialEq)]
pub struct Point {
    pub timestamp: String,
    pub utc_offset_min: i32,
    pub lat: f64,
    pub lon: f64,
    pub altitude: Option<f64>,
    pub horizontal_accuracy: f64,
    pub speed: f64,
    pub course: f64,
    pub source: String,
    pub event: Option<String>,
    pub synthetic: bool,
    pub break_before: bool,
    pub keep: bool,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct Tracks {
    #[serde(rename = "type")]
    pub kind: String,
    pub period: String,
    pub at: Option<String>,
    pub level: u8,
    pub features: Vec<Feature>,
    pub cursor: Option<String>,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct Feature {
    #[serde(rename = "type")]
    pub kind: String,
    pub geometry: Geometry,
    pub properties: Properties,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct Geometry {
    #[serde(rename = "type")]
    pub kind: String,
    pub coordinates: Vec<Vec<[f64; 2]>>,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct Properties {
    pub date: String,
    pub lines: Vec<LineProps>,
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct LineProps {
    pub source: String,
    pub mean_speed_mps: Option<f64>,
    pub visits: u32,
}

#[derive(Clone, Copy, Debug, Deserialize)]
pub struct Circle {
    pub lat: f64,
    pub lon: f64,
    pub radius_m: f64,
}

#[derive(Deserialize)]
pub struct Zones {
    pub zones: Vec<Circle>,
}

impl Tracks {
    pub fn vertices(&self) -> usize {
        self.features
            .iter()
            .flat_map(|f| &f.geometry.coordinates)
            .map(Vec::len)
            .sum()
    }
}

// ------------------------------------------------------------------ building ingest batches

/// One point as an Overland Feature with the trackex properties; `ts_ms` is UTC.
pub fn feature(p: &Point, device_id: &str) -> String {
    let (ts_ms, _) = hub::api::ingest::parse_timestamp(&p.timestamp).unwrap();
    let local = format_utc_ms(ts_ms + i64::from(p.utc_offset_min) * 60_000);
    let off = p.utc_offset_min.abs();
    let sign = if p.utc_offset_min < 0 { '-' } else { '+' };
    let ts = format!(
        "{}{sign}{:02}:{:02}",
        local.trim_end_matches('Z'),
        off / 60,
        off % 60
    );
    let altitude = p.altitude.map_or("null".to_owned(), |a| a.to_string());
    let event = p
        .event
        .as_ref()
        .map_or(String::new(), |e| format!(r#","trackex_event":"{e}""#));
    format!(
        concat!(
            r#"{{"type":"Feature","geometry":{{"type":"Point","coordinates":[{},{}]}},"#,
            r#""properties":{{"timestamp":"{}","speed":{},"horizontal_accuracy":{},"#,
            r#""altitude":{},"course":{},"device_id":"{}","trackex_source":"{}"{},"#,
            r#""trackex_synthetic":{},"trackex_break":{},"trackex_keep":{}}}}}"#
        ),
        p.lon,
        p.lat,
        ts,
        p.speed,
        p.horizontal_accuracy,
        altitude,
        p.course,
        device_id,
        p.source,
        event,
        p.synthetic,
        p.break_before,
        p.keep,
    )
}

/// A phone point at `(lat, lon)`, `ts_ms` UTC, offset +60 minutes.
pub fn phone_point(ts_ms: i64, lat: f64, lon: f64) -> Point {
    Point {
        timestamp: format_utc_ms(ts_ms),
        utc_offset_min: 60,
        lat,
        lon,
        altitude: Some(200.0),
        horizontal_accuracy: 5.0,
        speed: 5.0,
        course: 90.0,
        source: "phone".into(),
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
    }
}

pub fn ts_ms(p: &Point) -> i64 {
    hub::api::ingest::parse_timestamp(&p.timestamp).unwrap().0
}

/// `(lat, lon)` of local metres `(x, y)` around `(lat0, lon0)`.
pub fn unproject(lat0: f64, lon0: f64, x: f64, y: f64) -> (f64, f64) {
    let lat = lat0 + (y / EARTH_RADIUS_M).to_degrees();
    let lon = lon0 + (x / (EARTH_RADIUS_M * lat0.to_radians().cos())).to_degrees();
    (lat, lon)
}

fn gap(p: &Point, c: &Circle) -> f64 {
    edge_circle_gap((p.lat, p.lon), (p.lat, p.lon), (c.lat, c.lon), c.radius_m)
}

fn inside_any(p: &Point, zones: &[Circle]) -> bool {
    zones.iter().any(|c| gap(p, c) < 0.0)
}

/// The parts `(start, end)`, as fractions of the raw edge `a`-`b`, inside the union of the zones,
/// overlapping parts merged; and whether the edge comes within the keep margin of a zone.
fn inside_parts(a: &Point, b: &Point, zones: &[Circle]) -> (bool, Vec<(f64, f64)>) {
    let mut near = false;
    let mut parts = Vec::new();
    for c in zones {
        let edge = edge_circle_gap((a.lat, a.lon), (b.lat, b.lon), (c.lat, c.lon), c.radius_m);
        near |= edge <= KEEP_MARGIN_M;
        let pa = project(c.lat, c.lon, a.lat, a.lon);
        let pb = project(c.lat, c.lon, b.lat, b.lon);
        let (dx, dy) = (pb.0 - pa.0, pb.1 - pa.1);
        let len2 = dx * dx + dy * dy;
        let ends_outside = gap(a, c) >= 0.0 && gap(b, c) >= 0.0;
        if len2 == 0.0 || (ends_outside && edge > -RIM_TOLERANCE_M) {
            continue;
        }
        let qb = 2.0 * (pa.0 * dx + pa.1 * dy);
        let disc = qb * qb - 4.0 * len2 * (pa.0 * pa.0 + pa.1 * pa.1 - c.radius_m * c.radius_m);
        if disc <= 0.0 {
            continue;
        }
        let start = ((-qb - disc.sqrt()) / (2.0 * len2)).max(0.0);
        let end = ((-qb + disc.sqrt()) / (2.0 * len2)).min(1.0);
        if end > start {
            parts.push((start, end));
        }
    }
    parts.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut merged: Vec<(f64, f64)> = Vec::new();
    for part in parts {
        match merged.last_mut() {
            Some(last) if part.0 <= last.1 => last.1 = last.1.max(part.1),
            _ => merged.push(part),
        }
    }
    (near, merged)
}

/// A rim point at fraction `t` of `a`-`b`, moved by millimetres until no zone holds it. An entry
/// point (back outside) takes its fields from `b` and carries the break; an exit point from `a`.
fn rim_point(a: &Point, b: &Point, t: f64, zones: &[Circle], entry: bool) -> Point {
    let length = hub::geo::haversine_m(a.lat, a.lon, b.lat, b.lon);
    let step = if length > 0.0 { 0.001 / length } else { 0.0 };
    let mut p = if entry { b } else { a }.clone();
    let mut u = t;
    for tries in 0.. {
        p.lat = a.lat + (b.lat - a.lat) * u;
        p.lon = a.lon + (b.lon - a.lon) * u;
        if step == 0.0 || tries == 2000 || !inside_any(&p, zones) {
            break;
        }
        u = (u + if entry { step } else { -step }).clamp(0.0, 1.0);
    }
    let (ta, tb) = (ts_ms(a), ts_ms(b));
    p.timestamp = format_utc_ms(ta + ((tb - ta) as f64 * u).round() as i64);
    p.event = None;
    p.synthetic = true;
    p.break_before = entry;
    p.keep = true;
    p
}

/// What the phone keeps of a hidden fix: its time, at the centre of the zone it lies deepest in.
fn anchored(p: &Point, zones: &[Circle]) -> Point {
    let mut a = p.clone();
    if let Some(c) = zones
        .iter()
        .filter(|c| gap(p, c) < 0.0)
        .min_by(|a, b| gap(p, a).total_cmp(&gap(p, b)))
    {
        (a.lat, a.lon) = (c.lat, c.lon);
        a.altitude = None;
        (a.horizontal_accuracy, a.speed, a.course) = (-1.0, -1.0, -1.0);
    }
    a
}

/// Appends a rim point, unless it shares the storage key (source and millisecond) of the point
/// before it: a sink would drop it, so the break it carries passes to the next point.
fn emit_rim(out: &mut Vec<Point>, mut p: Point, owed: &mut bool) {
    p.break_before |= *owed;
    if out
        .last()
        .is_some_and(|l| l.source == p.source && ts_ms(l) == ts_ms(&p))
    {
        *owed = p.break_before;
        return;
    }
    *owed = false;
    out.push(p);
}

/// The phone's zone filter (`Sources/TrackexCore/Zones/ZoneFilter.swift`) over one source's raw
/// track from a fresh state to its finish. [`zone_cases`] pins it to the phone's output.
pub fn zone_filter(raw: &[Point], zones: &[Circle]) -> Vec<Point> {
    let mut out: Vec<Point> = Vec::new();
    // The last raw fix (anchored when hidden) with whether it was hidden, and the last outside
    // point, which waits for the raw edge to its successor.
    let mut previous: Option<(Point, bool)> = None;
    let mut held: Option<Point> = None;
    for p in raw {
        // No raw edge joins across a break or a sampling gap.
        if previous
            .as_ref()
            .is_some_and(|(a, _)| p.break_before || ts_ms(p) - ts_ms(a) > 600_000)
        {
            out.extend(held.take());
            previous = None;
        }
        let inside = inside_any(p, zones);
        let mut candidate = p.clone();
        candidate.keep |= zones.iter().any(|c| gap(p, c) <= KEEP_MARGIN_M);
        if let Some((a, hidden)) = &previous {
            let (near, parts) = inside_parts(a, p, zones);
            if let Some(mut h) = held.take() {
                h.keep |= near;
                out.push(h);
            }
            let mut owed = *hidden;
            for (start, end) in parts {
                if start > 0.0 {
                    emit_rim(&mut out, rim_point(a, p, start, zones, false), &mut owed);
                }
                owed = true;
                if end < 1.0 {
                    emit_rim(&mut out, rim_point(a, p, end, zones, true), &mut owed);
                }
            }
            candidate.keep |= near;
            candidate.break_before |= owed;
        }
        previous = Some((anchored(p, zones), inside));
        held = (!inside).then_some(candidate);
    }
    out.extend(held);
    out
}

// ------------------------------------------------------------------ zone fixtures

/// One expected point of a [`ZoneCase`]: milliseconds after its start, metres east of the zone
/// centre, then `synthetic`, `break_before` and `keep`.
pub type Expected = (i64, f64, bool, bool, bool);

/// A raw phone track past a zone of radius 100 m and what the phone stores of it, computed by
/// hand from the phone's rules. Every point lies due east or west of the zone centre.
pub struct ZoneCase {
    pub name: &'static str,
    pub zones: Vec<Circle>,
    pub raw: Vec<Point>,
    pub expected: Vec<Expected>,
    /// Lines the hub draws from the stored points.
    pub lines: usize,
}

/// The centre of every [`ZoneCase`] zone.
pub const CASE_CENTRE: (f64, f64) = (47.5, 19.0);

/// The shared zone fixtures, their tracks starting at `start_ms`.
pub fn zone_cases(start_ms: i64) -> Vec<ZoneCase> {
    let zone = Circle {
        lat: CASE_CENTRE.0,
        lon: CASE_CENTRE.1,
        radius_m: 100.0,
    };
    let at = |ms: i64, x: f64| {
        let (lat, lon) = unproject(zone.lat, zone.lon, x, 0.0);
        phone_point(start_ms + ms, lat, lon)
    };
    let mut broken = at(20_000, 300.0);
    broken.break_before = true;
    vec![
        // The hidden fix at +60 m is anchored at the centre, so the way out is timed from there:
        // a third of the way from 40 s to 60 s, not from the fix itself.
        ZoneCase {
            name: "duplicate circles",
            zones: vec![zone, zone],
            raw: vec![
                at(0, -700.0),
                at(20_000, -300.0),
                at(40_000, 60.0),
                at(60_000, 300.0),
                at(80_000, 700.0),
            ],
            expected: vec![
                (0, -700.0, false, false, false),
                (20_000, -300.0, false, false, true),
                (31_111, -100.0, true, false, true),
                (46_667, 100.0, true, true, true),
                (60_000, 300.0, false, false, true),
                (80_000, 700.0, false, false, false),
            ],
            lines: 2,
        },
        // Neither a break nor a gap over 600 s has a raw edge, so no rim point.
        ZoneCase {
            name: "broken incoming edge",
            zones: vec![zone],
            raw: vec![at(0, -300.0), broken, at(621_000, -300.0)],
            expected: vec![
                (0, -300.0, false, false, false),
                (20_000, 300.0, false, true, false),
                (621_000, -300.0, false, false, false),
            ],
            lines: 0,
        },
        // Both rim points of a 2 ms edge round to 1 ms: the second goes, its break does not.
        ZoneCase {
            name: "shared timestamps",
            zones: vec![zone],
            raw: vec![at(0, -250.0), at(2, 250.0)],
            expected: vec![
                (0, -250.0, false, false, true),
                (1, -100.0, true, false, true),
                (2, 250.0, false, true, true),
            ],
            lines: 1,
        },
    ]
}

// ------------------------------------------------------------------ checks

/// Rim tolerance of interface 3: a line closer than this to a rim still counts as outside.
pub const RIM_TOLERANCE_M: f64 = 0.1;

/// Panics when a vertex pair of any line enters `circle` beyond the rim tolerance.
pub fn assert_no_line_enters(tracks: &Tracks, circle: &Circle, what: &str) {
    for f in &tracks.features {
        for line in &f.geometry.coordinates {
            for w in line.windows(2) {
                let g = edge_circle_gap(
                    (w[0][1], w[0][0]),
                    (w[1][1], w[1][0]),
                    (circle.lat, circle.lon),
                    circle.radius_m,
                );
                assert!(
                    g >= -RIM_TOLERANCE_M,
                    "{what}: level {} line {w:?} enters the circle by {g} m",
                    tracks.level
                );
            }
        }
    }
}

/// Panics when a line joins two of its source's stored points that a break, an arrival or a gap
/// over 600 s separates, or holds a vertex that is not a later stored point of its source.
/// Source switches are not checked here.
pub fn assert_no_join_across_breaks(tracks: &Tracks, detail: &[Point], what: &str) {
    for f in &tracks.features {
        // Lines of one source follow each other in time; each vertex is looked up after the
        // previous one, so a later point at the same place (an `arrived` then `left` stop) maps
        // to its own stored point.
        let mut last_of: std::collections::HashMap<&str, usize> = Default::default();
        assert_eq!(
            f.geometry.coordinates.len(),
            f.properties.lines.len(),
            "{what}: level {} lines and descriptions differ in number",
            tracks.level
        );
        for (line, props) in f.geometry.coordinates.iter().zip(&f.properties.lines) {
            let seq: Vec<&Point> = detail.iter().filter(|p| p.source == props.source).collect();
            let mut from = last_of.get(props.source.as_str()).map_or(0, |i| i + 1);
            let mut indices = Vec::new();
            for v in line {
                let i = (from..seq.len())
                    .find(|&k| seq[k].lon == v[0] && seq[k].lat == v[1])
                    .unwrap_or_else(|| panic!("{what}: vertex {v:?} is not a later stored point"));
                indices.push(i);
                from = i + 1;
            }
            last_of.insert(props.source.as_str(), *indices.last().unwrap());
            for w in indices.windows(2) {
                for k in w[0] + 1..=w[1] {
                    let (a, b) = (seq[k - 1], seq[k]);
                    assert!(
                        !b.break_before,
                        "{what}: level {} joins across a break at {}",
                        tracks.level, b.timestamp
                    );
                    assert!(
                        a.event.as_deref() != Some("arrived"),
                        "{what}: joins across an arrival at {}",
                        a.timestamp
                    );
                    assert!(
                        ts_ms(b) - ts_ms(a) <= 600_000,
                        "{what}: joins across a gap at {}",
                        b.timestamp
                    );
                }
            }
        }
    }
}

// ------------------------------------------------------------------ synthetic history

/// A small deterministic generator (xorshift64*).
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }

    pub fn next_u64(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    /// Uniform in `[lo, hi)`.
    pub fn range(&mut self, lo: f64, hi: f64) -> f64 {
        lo + (hi - lo) * ((self.next_u64() >> 11) as f64 / (1u64 << 53) as f64)
    }
}

/// Writes a synthetic history of `days` local days with `per_day` phone points each straight
/// into the database: every day holds two drives and two walks from a home area, sampled every
/// 5 s on roads of straight legs with turns, with 3 m of position noise and gaps of over 600 s
/// between trips. Returns the number of points written.
pub fn write_synthetic_history(conn: &mut Connection, days: i64, per_day: usize) -> usize {
    const HOME: (f64, f64) = (47.4979, 19.0402);
    // 2020-01-01T00:00:00Z
    const START_MS: i64 = 1_577_836_800_000;
    let mut rng = Rng::new(0x7ac4_e11e);
    let tx = conn.transaction().unwrap();
    let mut written = 0;
    {
        let mut stmt = tx
            .prepare(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
                 horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
                 VALUES ('synthetic', ?1, 60, ?2, ?3, ?4, 120.0, 5.0, ?5, -1.0, 'phone', NULL,
                 0, 0, 0)",
            )
            .unwrap();
        for d in 0..days {
            // Trips start at 07:00 local (06:00 UTC).
            let mut t = START_MS + d * 86_400_000 + 6 * 3_600_000;
            let day = &format_utc_ms(t + 3_600_000)[..10];
            let trips = [(15.0, 800.0, 3000.0), (1.4, 100.0, 400.0)];
            let per_trip = per_day / 4;
            for trip in 0..4 {
                let (speed, leg_lo, leg_hi) = trips[trip % 2];
                let n = if trip == 3 {
                    per_day - 3 * per_trip
                } else {
                    per_trip
                };
                let (mut x, mut y) = (rng.range(-5000.0, 5000.0), rng.range(-5000.0, 5000.0));
                let mut heading = rng.range(0.0, std::f64::consts::TAU);
                let mut leg_left = rng.range(leg_lo, leg_hi);
                for _ in 0..n {
                    let (lat, lon) = unproject(
                        HOME.0,
                        HOME.1,
                        x + rng.range(-3.0, 3.0),
                        y + rng.range(-3.0, 3.0),
                    );
                    stmt.execute(rusqlite::params![t, day, lat, lon, speed])
                        .unwrap();
                    written += 1;
                    let step = speed * 5.0;
                    x += step * heading.cos();
                    y += step * heading.sin();
                    leg_left -= step;
                    if leg_left <= 0.0 {
                        let turn = rng.range(30f64.to_radians(), 120f64.to_radians());
                        heading += if rng.next_u64().is_multiple_of(2) {
                            turn
                        } else {
                            -turn
                        };
                        leg_left = rng.range(leg_lo, leg_hi);
                    }
                    t += 5000;
                }
                // Stay put for 20 minutes before the next trip.
                t += 1_200_000;
            }
        }
    }
    tx.commit().unwrap();
    written
}

/// Stores `points` straight into the database under `device_id`, in one transaction.
pub fn insert_direct(conn: &mut Connection, points: &[Point], device_id: &str) {
    use hub::store::points::{Event, NewPoint, Source, insert_point};
    let tx = conn.transaction().unwrap();
    for p in points {
        let source = match p.source.as_str() {
            "phone" => Source::Phone,
            "watch" => Source::Watch,
            "health" => Source::Health,
            "gpx" => Source::Gpx,
            "timeline" => Source::Timeline,
            _ => Source::Overland,
        };
        let event = match p.event.as_deref() {
            Some("arrived") => Some(Event::Arrived),
            Some("left") => Some(Event::Left),
            _ => None,
        };
        let np = NewPoint {
            device_id: device_id.to_owned(),
            ts_ms: ts_ms(p),
            utc_offset_min: p.utc_offset_min,
            lat: p.lat,
            lon: p.lon,
            altitude: p.altitude,
            horizontal_accuracy: p.horizontal_accuracy,
            speed: p.speed,
            course: p.course,
            source,
            event,
            synthetic: p.synthetic,
            break_before: p.break_before,
            keep: p.keep,
            import_run: None,
        };
        assert!(insert_point(&tx, &np).unwrap());
    }
    tx.commit().unwrap();
}
