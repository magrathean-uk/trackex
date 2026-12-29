//! Synthetic history for the v1.1 map-at-scale benchmark.
//!
//! Deterministic (fixed seed) and synthetic only: every position is local metres around an
//! origin in the open Atlantic, so no real coordinates appear anywhere. A few places (home, work,
//! a gym, shops and friends within 25 km, far destinations up to 250 km) are joined by fixed
//! routes of straight legs with turns, so repeated trips overlap as real commutes do. Drives run
//! at 8 to 33 m/s sampled every 5 s, walks at 1.4 m/s every 10 s (every 2 s when a day needs
//! filling), with 3 to 4 m of position noise and gaps of over 600 s between trips. Saturdays hold
//! a watch hike. Three zones are applied with the test support's synthetic zone cut (rim points and
//! breaks like the phone's, not a reference for them), and three areas are meant to be deleted
//! through the hub afterwards.

use std::collections::HashMap;

use crate::synth::{Circle, Point, Rng, phone_point, synthetic_zone_cut, unproject};
use hub::geo::format_utc_ms;

pub const ORIGIN: (f64, f64) = (45.0, -30.0);
/// 2026-01-01T00:00:00Z: the history ends the day before.
const END_MS: i64 = 1_767_225_600_000;
const DAY_MS: i64 = 86_400_000;
const SEED: u64 = 0x5eed_0b11_a7c4_e11e;

type Metres = (f64, f64);

pub struct World {
    places: Vec<Metres>,
    far: Vec<usize>,
    pub zones: Vec<Circle>,
    pub deleted: Vec<Circle>,
    routes: HashMap<(usize, usize), Vec<Metres>>,
    /// Every day drives to places never visited before, instead of the repeating commute.
    pub wide: bool,
}

/// One day's raw tracks per source, before the zone filter.
pub struct DayTracks {
    pub phone: Vec<Point>,
    pub watch: Vec<Point>,
}

/// Days of a history of `points` points: about a thousand points a day.
pub fn days_for(points: usize) -> i64 {
    (points / 1000).clamp(60, 3650) as i64
}

/// `(lat, lon)` of local metres around the origin.
fn at(m: Metres) -> (f64, f64) {
    unproject(ORIGIN.0, ORIGIN.1, m.0, m.1)
}

fn circle(m: Metres, radius_m: f64) -> Circle {
    let (lat, lon) = at(m);
    Circle { lat, lon, radius_m }
}

/// The generator of one numbered stream of the synthetic fixture: each part of the history (the
/// places, a route, a day) draws from its own, so it repeats whatever else was drawn. Not for
/// secrets.
fn rng_for(stream: u64) -> Rng {
    let mut rng = Rng::new(SEED ^ stream.wrapping_add(1).wrapping_mul(0x9e37_79b9_7f4a_7c15));
    for _ in 0..8 {
        rng.next_u64();
    }
    rng
}

impl World {
    pub fn new() -> Self {
        let mut rng = rng_for(0);
        let mut places: Vec<Metres> = vec![(0.0, 0.0), (7500.0, 3200.0), (-3800.0, 1900.0)];
        for _ in 3..13 {
            places.push((
                rng.range(-25_000.0, 25_000.0),
                rng.range(-25_000.0, 25_000.0),
            ));
        }
        let mut far = Vec::new();
        for _ in 0..6 {
            let (r, a) = (
                rng.range(60_000.0, 250_000.0),
                rng.range(0.0, std::f64::consts::TAU),
            );
            far.push(places.len());
            places.push((r * a.cos(), r * a.sin()));
        }
        let zones = vec![
            circle(places[0], 120.0),
            circle(places[1], 150.0),
            circle(places[2], 100.0),
        ];
        let deleted = vec![
            circle(places[4], 300.0),
            circle(places[7], 1000.0),
            circle(places[far[2]], 2000.0),
        ];
        Self {
            places,
            far,
            zones,
            deleted,
            routes: HashMap::new(),
            wide: false,
        }
    }

    /// The fixed road route from place `a` to place `b`: legs that wander round the straight line.
    fn route(&mut self, a: usize, b: usize) -> Vec<Metres> {
        let (lo, hi) = (a.min(b), a.max(b));
        let places = &self.places;
        let mut route = self
            .routes
            .entry((lo, hi))
            .or_insert_with(|| {
                let mut rng = rng_for(1_000 + (lo * 64 + hi) as u64);
                wander(places[lo], places[hi], &mut rng)
            })
            .clone();
        if a > b {
            route.reverse();
        }
        route
    }

    /// A route from home to a place never visited before, and back: the wide variety history, in
    /// which no two days share a route.
    fn fresh_trip(&self, rng: &mut Rng) -> (Vec<Metres>, Vec<Metres>) {
        let (r, a) = (
            if rng.next_u64() % 100 < 80 {
                rng.range(2_000.0, 25_000.0)
            } else {
                rng.range(25_000.0, 250_000.0)
            },
            rng.range(0.0, std::f64::consts::TAU),
        );
        let out = wander(self.places[0], (r * a.cos(), r * a.sin()), rng);
        let mut back = out.clone();
        back.reverse();
        (out, back)
    }

    /// A random loop walk from place `from` of about `length_m` metres.
    fn loop_walk(&self, from: usize, length_m: f64, rng: &mut Rng) -> Vec<Metres> {
        let start = self.places[from];
        let (mut x, mut y) = start;
        let mut heading = rng.range(0.0, std::f64::consts::TAU);
        let mut route = vec![start];
        let mut left = length_m * 0.8;
        while left > 0.0 {
            let leg = rng.range(80.0, 300.0).min(left);
            x += leg * heading.cos();
            y += leg * heading.sin();
            route.push((x, y));
            heading += rng.range(-1.6, 1.6);
            left -= leg;
        }
        // Home again in a straight line.
        route.push(start);
        route
    }

    /// The raw tracks of local day `d` (0-based) of `days`, `budget` points in all.
    pub fn day(&mut self, d: i64, days: i64, budget: usize) -> DayTracks {
        let mut rng = rng_for(10_000 + d as u64);
        let midnight = END_MS - (days - d) * DAY_MS;
        let weekday = (midnight / DAY_MS + 4).rem_euclid(7); // 0 is Sunday
        let hour = |h: f64| midnight + (h * 3_600_000.0) as i64;
        // (start, route, speed m/s, sample interval ms, watch)
        let mut trips: Vec<(i64, Vec<Metres>, f64, i64, bool)> = Vec::new();
        let drive = |rng: &mut Rng| rng.range(11.0, 20.0);
        let spot = |rng: &mut Rng| 3 + (rng.next_u64() % 10) as usize;
        let far_day = d % 25 == 12;
        if self.wide {
            for h in [7.0, 12.0, 17.0] {
                let (out, back) = self.fresh_trip(&mut rng);
                trips.push((hour(h), out, drive(&mut rng), 5000, false));
                trips.push((hour(h + 2.5), back, drive(&mut rng), 5000, false));
            }
        } else if far_day {
            let k = self.far[(d / 25) as usize % self.far.len()];
            let (out, back) = (self.route(0, k), self.route(k, 0));
            trips.push((hour(7.0), out, 28.0, 5000, false));
            trips.push((hour(14.0), back, 28.0, 5000, false));
        } else if (1..=5).contains(&weekday) {
            trips.push((hour(6.5), self.route(0, 1), drive(&mut rng), 5000, false));
            if rng.next_u64() % 100 < 40 {
                let k = spot(&mut rng);
                trips.push((hour(15.5), self.route(1, k), drive(&mut rng), 5000, false));
                trips.push((hour(16.4), self.route(k, 0), drive(&mut rng), 5000, false));
            } else if rng.next_u64() % 100 < 30 {
                trips.push((hour(15.5), self.route(1, 2), drive(&mut rng), 5000, false));
                trips.push((hour(16.9), self.route(2, 0), drive(&mut rng), 5000, false));
            } else {
                trips.push((hour(15.5), self.route(1, 0), drive(&mut rng), 5000, false));
            }
        } else {
            for h in [8.0, 12.5] {
                let k = spot(&mut rng);
                trips.push((hour(h), self.route(0, k), drive(&mut rng), 5000, false));
                trips.push((
                    hour(h + 1.5),
                    self.route(k, 0),
                    drive(&mut rng),
                    5000,
                    false,
                ));
            }
            if weekday == 6 {
                let hike = self.loop_walk(0, 1.5 * 5400.0, &mut rng);
                trips.push((hour(9.0), hike, 1.5, 5000, true));
            }
        }
        let mut tracks = DayTracks {
            phone: Vec::new(),
            watch: Vec::new(),
        };
        for (start, route, speed, dt, watch) in trips {
            let (source, out) = if watch {
                ("watch", &mut tracks.watch)
            } else {
                ("phone", &mut tracks.phone)
            };
            sample(&route, speed, dt, start, &mut rng, source, out);
        }
        let mut total = tracks.phone.len() + tracks.watch.len();
        if total < budget {
            // Fill the day with a neighbourhood walk sampled every 2 s.
            let need = budget - total;
            let walk = self.loop_walk(0, need as f64 * 2.0 * 1.4 * 1.1, &mut rng);
            sample(
                &walk,
                1.4,
                2000,
                hour(19.0),
                &mut rng,
                "phone",
                &mut tracks.phone,
            );
            total = tracks.phone.len() + tracks.watch.len();
        }
        // Over budget: the last points are not recorded (the phone went flat).
        let mut over = total.saturating_sub(budget);
        let cut = over.min(tracks.phone.len());
        tracks.phone.truncate(tracks.phone.len() - cut);
        over -= cut;
        tracks
            .watch
            .truncate(tracks.watch.len() - over.min(tracks.watch.len()));
        tracks
    }

    /// The synthetic zone cut over both sources' tracks.
    pub fn filtered(&self, raw: DayTracks) -> (Vec<Point>, Vec<Point>) {
        (
            synthetic_zone_cut(&raw.phone, &self.zones),
            synthetic_zone_cut(&raw.watch, &self.zones),
        )
    }

    /// First and last local date of a history of `days` days.
    pub fn span(days: i64) -> (String, String) {
        let date =
            |d: i64| format_utc_ms(END_MS - (days - d) * DAY_MS + DAY_MS / 2)[..10].to_owned();
        (date(0), date(days - 1))
    }
}

/// Legs from `p` to `q` that wander round the straight line.
fn wander(p: Metres, q: Metres, rng: &mut Rng) -> Vec<Metres> {
    let dist = (q.0 - p.0).hypot(q.1 - p.1);
    let legs = (3.0 + dist / 1200.0).min(80.0) as usize;
    let (nx, ny) = (-(q.1 - p.1) / dist, (q.0 - p.0) / dist);
    let spread = dist / legs as f64 * 0.7;
    let mut route = vec![p];
    for i in 1..legs {
        let f = i as f64 / legs as f64;
        let w = rng.range(-spread, spread);
        route.push((
            p.0 + (q.0 - p.0) * f + nx * w,
            p.1 + (q.1 - p.1) * f + ny * w,
        ));
    }
    route.push(q);
    route
}

/// Appends the samples of a drive or walk along `route`, starting at `t0` (UTC ms).
fn sample(
    route: &[Metres],
    speed: f64,
    dt_ms: i64,
    t0: i64,
    rng: &mut Rng,
    source: &str,
    out: &mut Vec<Point>,
) {
    let mut cumulative = vec![0.0];
    for w in route.windows(2) {
        cumulative.push(cumulative.last().unwrap() + (w[1].0 - w[0].0).hypot(w[1].1 - w[0].1));
    }
    let total = *cumulative.last().unwrap();
    let noise = if speed > 5.0 { 3.0 } else { 4.0 };
    let (mut s, mut seg, mut t) = (0.0, 0, t0);
    loop {
        while seg + 2 < route.len() && s > cumulative[seg + 1] {
            seg += 1;
        }
        let (a, b) = (route[seg], route[seg + 1]);
        let len = (cumulative[seg + 1] - cumulative[seg]).max(1e-6);
        let f = ((s - cumulative[seg]) / len).clamp(0.0, 1.0);
        let (x, y) = (a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f);
        let v = speed * rng.range(0.75, 1.25);
        let (lat, lon) = at((x + rng.range(-noise, noise), y + rng.range(-noise, noise)));
        let mut p = phone_point(t, lat, lon);
        p.source = source.to_owned();
        p.speed = v;
        p.course = (90.0 - (b.1 - a.1).atan2(b.0 - a.0).to_degrees()).rem_euclid(360.0);
        p.horizontal_accuracy = rng.range(4.0, 16.0);
        p.altitude = Some(rng.range(100.0, 140.0));
        out.push(p);
        if s >= total {
            break;
        }
        s = (s + v * dt_ms as f64 / 1000.0).min(total);
        t += dt_ms;
    }
}
