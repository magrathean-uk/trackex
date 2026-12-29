//! v1.1 "map at scale" benchmark, hub side (task V11-BENCH). Measurement only.
//!
//! For each size it writes a deterministic synthetic history (see `generator`) through the hub's
//! real ingest path (POST /v1/ingest/overland over loopback HTTP, batches of 1000), applies three
//! deleted areas through POST /v1/points/delete-area, then asks for the all-time history the way
//! the phone does: GET /v1/tracks?period=all&level=L at every level, following every cursor page,
//! GET /v1/days and route tiles (GET /v1/tiles, v1.1: see `tile_passes`). It reports reply size, wall time (request sent to last byte read, loopback)
//! and the peak resident size of this process (hub, client and generator share it; sampled with
//! ps every 50 ms). The first level 3 read is cold and may be partial. Every day is then warmed
//! before any other read, with dumps on or off, and a partial warm read fails the run.
//! Every reply page is dumped under the output directory, for the phone-side benchmark to decode.
//!
//! Run (from the repository root, on an idle machine):
//!   TRACKEX_BENCH_SIZES=100000,500000,1000000 CARGO_TARGET_DIR=$CLEAN_DEV_BUILDS/trackex/cargo \
//!     cargo run --release -j 3 --manifest-path hub/Cargo.toml --features bench --example v11_bench
//!
//! Environment: TRACKEX_BENCH_SIZES (default 100000,500000,1000000), TRACKEX_BENCH_OUT (default
//! $CLEAN_DEV_BUILDS/trackex/bench/v11), TRACKEX_BENCH_DUMP=0 to skip dumping the replies,
//! TRACKEX_BENCH_VARIETY=wide (every day drives to places never visited before; the default repeats
//! a commute and a few outings, which the hub merges into few lines), TRACKEX_BENCH_REPS (default 3) reads of each warm pass, of which the fastest is reported.
//! The dumps hold synthetic coordinates and must never be committed.

#[path = "../../tests/support/synth.rs"]
mod synth;

mod generator;

use std::fmt::Write as _;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use synth::Hub;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// Peak resident size of this process between `start` and `stop`, sampled with ps.
struct Sampler {
    peak: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
    thread: std::thread::JoinHandle<()>,
}

fn rss_kb() -> u64 {
    Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(0)
}

impl Sampler {
    fn start() -> Self {
        let peak = Arc::new(AtomicU64::new(rss_kb()));
        let stop = Arc::new(AtomicBool::new(false));
        let (p, s) = (Arc::clone(&peak), Arc::clone(&stop));
        let thread = std::thread::spawn(move || {
            while !s.load(Ordering::Relaxed) {
                p.fetch_max(rss_kb(), Ordering::Relaxed);
                std::thread::sleep(Duration::from_millis(50));
            }
        });
        Self { peak, stop, thread }
    }

    /// Peak in MiB.
    fn stop(self) -> f64 {
        self.stop.store(true, Ordering::Relaxed);
        let _ = self.thread.join();
        self.peak.fetch_max(rss_kb(), Ordering::Relaxed);
        self.peak.load(Ordering::Relaxed) as f64 / 1024.0
    }
}

struct Reply {
    status: u16,
    body: Vec<u8>,
    /// Answered `Cache-Control: no-store`: a partial page (cold days left out).
    partial: bool,
}

/// Whether a reply head marks the page partial: the hub answers a page that left cold days out
/// with `Cache-Control: no-store` and no `ETag`.
fn is_partial(head: &str) -> bool {
    head.lines().any(|l| {
        l.split_once(':').is_some_and(|(k, v)| {
            k.trim().eq_ignore_ascii_case("cache-control")
                && v.to_ascii_lowercase().contains("no-store")
        })
    })
}

async fn http(
    addr: SocketAddr,
    bearer: &str,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> Reply {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    let mut head = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Authorization: Bearer {bearer}\r\nContent-Length: {}\r\n",
        body.len()
    );
    if !body.is_empty() {
        head.push_str("Content-Type: application/json\r\n");
    }
    for (k, v) in headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let status = std::str::from_utf8(&raw[9..12]).unwrap().parse().unwrap();
    let partial = is_partial(&String::from_utf8_lossy(&raw[..split]));
    raw.drain(..split + 4);
    Reply {
        status,
        body: raw,
        partial,
    }
}

/// The `cursor` member at the end of a history reply.
fn next_cursor(body: &[u8]) -> Option<String> {
    let key = b"\"cursor\":";
    let at = body.windows(key.len()).rposition(|w| w == key)? + key.len();
    let rest = &body[at..];
    if rest.starts_with(b"null") {
        return None;
    }
    let text = std::str::from_utf8(&rest[1..]).ok()?;
    Some(text[..text.find('"')?].to_owned())
}

#[derive(Default)]
struct Pass {
    pages: usize,
    bytes: usize,
    secs: f64,
    max_page_secs: f64,
    max_page_bytes: usize,
    vertices: usize,
    items: usize,
    lines: usize,
    /// Pages answered partial.
    partial_pages: usize,
}

/// The all-time tracks passes in order: name, level, whether its first read is dumped for the
/// phone, and reads. The cold level 3 read may be partial, so the phone's level 3 input is the
/// warmed read's (issue #188).
fn tracks_passes(reps: usize) -> [(&'static str, u8, bool, usize); 5] {
    [
        ("l3_cold", 3, false, 1),
        ("l3", 3, true, reps),
        ("l2", 2, true, reps),
        ("l1", 1, true, reps),
        ("l0", 0, true, reps),
    ]
}

/// Reads every page of `path` (a query without cursor), dumping each page as `<stem>-p<k>.json`.
/// Only the `cold` read may answer partial: a partial page fails the run anywhere else, since the
/// pass would time, and dump, less than the whole history.
async fn read_all(
    hub: &Hub,
    path: &str,
    cold: bool,
    dump: Option<(&Path, &str)>,
    item: &[u8],
) -> Pass {
    let mut pass = Pass::default();
    let mut cursor: Option<String> = None;
    loop {
        let url = match &cursor {
            Some(c) => format!("{path}&cursor={c}"),
            None => path.to_owned(),
        };
        let started = Instant::now();
        let reply = http(hub.addr, &hub.bearer, "GET", &url, &[], b"").await;
        let secs = started.elapsed().as_secs_f64();
        assert_eq!(reply.status, 200, "{path}");
        assert!(
            cold || !reply.partial,
            "{path}: page {} of a warm read is partial",
            pass.pages
        );
        pass.pages += 1;
        pass.bytes += reply.body.len();
        pass.secs += secs;
        pass.max_page_secs = pass.max_page_secs.max(secs);
        pass.max_page_bytes = pass.max_page_bytes.max(reply.body.len());
        // A vertex is a [ followed by a number; a line or the coordinate list is [[ .
        pass.vertices += reply
            .body
            .windows(2)
            .filter(|w| w[0] == b'[' && (w[1].is_ascii_digit() || w[1] == b'-'))
            .count();
        pass.items += count(&reply.body, item);
        pass.lines += count(&reply.body, b"\"mean_speed_mps\"");
        if reply.partial {
            pass.partial_pages += 1;
        }
        if let Some((dir, stem)) = dump {
            std::fs::write(
                dir.join(format!("{stem}-p{}.json", pass.pages - 1)),
                &reply.body,
            )
            .unwrap();
        }
        cursor = next_cursor(&reply.body);
        if cursor.is_none() {
            return pass;
        }
    }
}

fn count(haystack: &[u8], needle: &[u8]) -> usize {
    haystack
        .windows(needle.len())
        .filter(|w| *w == needle)
        .count()
}

/// The all-time tracks passes of `levels` (a comma list), each with the fastest of its reads and
/// that read's peak resident size. The cold read finds the history as it is; every day is warmed
/// before the first other read, and on return in any case, whatever was filtered out or dumped.
async fn tracks_reads(
    hub: &Hub,
    levels: &str,
    dump_dir: Option<&Path>,
    reps: usize,
) -> Vec<(&'static str, Pass, f64)> {
    let mut passes = Vec::new();
    let mut warmed = false;
    for (name, level, keep, reps) in tracks_passes(reps)
        .into_iter()
        .filter(|(_, level, _, _)| levels.split(',').any(|l| l == level.to_string()))
    {
        let cold = name == "l3_cold";
        if !cold && !warmed {
            warm_every_day(hub);
            warmed = true;
        }
        let path = format!("/v1/tracks?period=all&level={level}");
        let stem = format!("tracks-L{level}");
        let mut best: Option<(Pass, f64)> = None;
        for rep in 0..reps {
            let sampler = Sampler::start();
            let dump = (keep && rep == 0)
                .then(|| dump_dir.map(|d| (d, stem.as_str())))
                .flatten();
            let item = b"\"type\":\"Feature\",\"geometry\"";
            let pass = read_all(hub, &path, cold, dump, item).await;
            let peak = sampler.stop();
            if best.as_ref().is_none_or(|(b, _)| pass.secs < b.secs) {
                best = Some((pass, peak));
            }
        }
        let (pass, peak) = best.unwrap();
        eprintln!(
            "  {name}: {} pages, {:.1} MiB, {:.2} s, peak {peak:.0} MiB",
            pass.pages,
            mib(pass.bytes),
            pass.secs
        );
        passes.push((name, pass, peak));
    }
    if !warmed {
        warm_every_day(hub);
    }
    passes
}

/// A read does not build a cold history (it answers partial, no-store); the warmer does. Warms
/// every day in one go, as the background warmer would over its steps.
fn warm_every_day(hub: &Hub) {
    let started = Instant::now();
    hub.warm();
    eprintln!(
        "  warmed every day: {:.1} s",
        started.elapsed().as_secs_f64()
    );
}

/// The `z/x/y` tile that holds `(lat, lon)`.
fn tile_at(z: u8, lat: f64, lon: f64) -> (u8, u32, u32) {
    let (nx, ny) = hub::geo::tiles::normalised(lat, lon).unwrap();
    let n = f64::from(1u32 << z);
    (z, (nx * n) as u32, (ny * n) as u32)
}

/// The home tile at z16: the densest draw tile the phone asks for at street level. Home is the
/// generator's origin, which need not lie in the middle of its z13 parent.
fn street_tile() -> (u8, u32, u32) {
    tile_at(16, generator::ORIGIN.0, generator::ORIGIN.1)
}

fn db_bytes(hub: &Hub) -> u64 {
    ["hub.sqlite", "hub.sqlite-wal"]
        .iter()
        .filter_map(|n| std::fs::metadata(hub.dir.join(n)).ok())
        .map(|m| m.len())
        .sum()
}

fn mib(bytes: usize) -> f64 {
    bytes as f64 / 1_048_576.0
}

fn pass_json(p: &Pass, peak_mib: f64) -> String {
    format!(
        concat!(
            r#"{{"pages":{},"bytes":{},"mib":{:.2},"secs":{:.3},"max_page_secs":{:.3},"#,
            r#""max_page_mib":{:.2},"vertices":{},"items":{},"lines":{},"partial_pages":{},"#,
            r#""peak_rss_mib":{:.0}}}"#
        ),
        p.pages,
        p.bytes,
        mib(p.bytes),
        p.secs,
        p.max_page_secs,
        mib(p.max_page_bytes),
        p.vertices,
        p.items,
        p.lines,
        p.partial_pages,
        peak_mib
    )
}

async fn run_size(target: usize, out: &Path, dump: bool, reps: usize, wide: bool) -> String {
    let days = generator::days_for(target);
    let (first, last) = generator::World::span(days);
    let label = if wide {
        format!("{target}-wide")
    } else {
        target.to_string()
    };
    let dir = out.join(&label);
    let _ = std::fs::remove_dir_all(&dir);
    if dump {
        std::fs::create_dir_all(&dir).unwrap();
    }
    let dump_dir = dump.then_some(dir.as_path());
    eprintln!("size {target}: {days} days, {first}..{last}");

    let hub = Hub::start(&format!("v11-{label}")).await;
    let idle = rss_kb() as f64 / 1024.0;
    let mut world = generator::World::new();
    world.wide = wide;

    // Ingest through the real path; only the hub calls are timed.
    let sampler = Sampler::start();
    let (per_day, extra) = (target / days as usize, target % days as usize);
    let mut ingest_secs = 0.0;
    let mut sent = 0usize;
    for d in 0..days {
        let budget = per_day + usize::from((d as usize) < extra);
        let raw = world.day(d, days, budget);
        let (phone, watch) = world.filtered(raw);
        let mut features: Vec<String> = phone
            .iter()
            .map(|p| synth::feature(p, "bench-phone"))
            .collect();
        features.extend(watch.iter().map(|p| synth::feature(p, "bench-watch")));
        sent += features.len();
        let started = Instant::now();
        hub.ingest(&features).await;
        ingest_secs += started.elapsed().as_secs_f64();
        if d % 500 == 499 {
            eprintln!("  ingested {} days, {sent} points", d + 1);
        }
    }
    let ingest_peak = sampler.stop();
    let stored: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM points", [], |r| r.get(0))
        .unwrap();
    let synthetic: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM points WHERE synthetic = 1", [], |r| {
            r.get(0)
        })
        .unwrap();
    let db_after_ingest = db_bytes(&hub);

    // Deleted areas through the real endpoint.
    let sampler = Sampler::start();
    let started = Instant::now();
    let mut deleted = Vec::new();
    for c in &world.deleted {
        let body = format!(
            r#"{{"lat":{},"lon":{},"radius_m":{}}}"#,
            c.lat, c.lon, c.radius_m
        );
        let reply = http(
            hub.addr,
            &hub.bearer,
            "POST",
            "/v1/points/delete-area",
            &[],
            body.as_bytes(),
        )
        .await;
        assert_eq!(reply.status, 200);
        let text = String::from_utf8(reply.body).unwrap();
        deleted.push(
            text.trim_matches(|c: char| !c.is_ascii_digit())
                .parse::<usize>()
                .unwrap(),
        );
    }
    let delete_secs = started.elapsed().as_secs_f64();
    let delete_peak = sampler.stop();

    // All-time tracks at every level; the first read is partial on the cold history (a read builds at
    // most `SYNC_BUILD_POINTS` of cold days), then every day is warmed. Every other
    // pass is read `reps` times and the fastest is reported (the machine is shared; one sample is noise).
    let tracks = |level: u8| format!("/v1/tracks?period=all&level={level}");
    // TRACKEX_BENCH_TRACKS_LEVELS=3 reads only level 3 (the 20M rerun: levels 2 to 0 were measured
    // before, and level 0 alone dumps about 470 MiB).
    let levels = std::env::var("TRACKEX_BENCH_TRACKS_LEVELS").unwrap_or_else(|_| "3,2,1,0".into());
    let passes: Vec<(&str, String)> = tracks_reads(&hub, &levels, dump_dir, reps)
        .await
        .into_iter()
        .map(|(name, pass, peak)| (name, pass_json(&pass, peak)))
        .collect();

    // A revalidation with the current tag: the hub still builds and hashes the whole page.
    let (status, tag, _) = http_tagged(&hub, &tracks(3), &[]).await;
    assert_eq!(status, 200);
    assert!(!tag.is_empty(), "the warm level 3 read is partial: no ETag");
    let mut revalidate_secs = f64::MAX;
    for _ in 0..reps {
        let started = Instant::now();
        let revalidated = http(
            hub.addr,
            &hub.bearer,
            "GET",
            &tracks(3),
            &[("If-None-Match", &tag)],
            b"",
        )
        .await;
        revalidate_secs = revalidate_secs.min(started.elapsed().as_secs_f64());
        assert_eq!(revalidated.status, 304);
    }

    let tile_mode = tile_mode_passes(&hub, reps, &last).await;
    let tiles = tile_passes(&hub, reps, dump_dir).await;

    // The days list over the whole span (the map's distance bars).
    let sampler = Sampler::start();
    let days_pass = read_all(
        &hub,
        &format!("/v1/days?from={first}&to={last}"),
        false,
        dump_dir.map(|d| (d, "days")),
        b"\"date\":",
    )
    .await;
    let days_peak = sampler.stop();
    let db_final = db_bytes(&hub);

    if dump {
        let circle = |c: &synth::Circle| {
            format!(
                r#"{{"lat":{},"lon":{},"radius_m":{}}}"#,
                c.lat, c.lon, c.radius_m
            )
        };
        let list = |cs: &[synth::Circle]| cs.iter().map(circle).collect::<Vec<_>>().join(",");
        let mut meta = String::new();
        write!(
            meta,
            r#"{{"target":{target},"stored":{stored},"days":{days},"first":"{first}","last":"{last}","zones":[{}],"deleted":[{}]}}"#,
            list(&world.zones),
            list(&world.deleted)
        )
        .unwrap();
        std::fs::write(dir.join("meta.json"), meta).unwrap();
    }

    let mut line = String::new();
    write!(
        line,
        concat!(
            r#"{{"target":{},"wide":{},"days":{},"sent":{},"stored":{},"synthetic":{},"deleted_by_area":{:?},"#,
            r#""ingest_secs":{:.1},"ingest_points_per_sec":{:.0},"ingest_peak_rss_mib":{:.0},"#,
            r#""idle_rss_mib":{:.0},"delete_area_secs":{:.1},"delete_peak_rss_mib":{:.0},"#,
            r#""db_mib_after_ingest":{:.0},"db_mib_final":{:.0},"revalidate_l3_secs":{:.3},"#,
            r#""days_list":{},"tile_mode":{},"tiles":{}"#
        ),
        target,
        wide,
        days,
        sent,
        stored,
        synthetic,
        deleted,
        ingest_secs,
        sent as f64 / ingest_secs,
        ingest_peak,
        idle,
        delete_secs,
        delete_peak,
        db_after_ingest as f64 / 1_048_576.0,
        db_final as f64 / 1_048_576.0,
        revalidate_secs,
        pass_json(&days_pass, days_peak),
        tile_mode,
        tiles,
    )
    .unwrap();
    for (name, json) in &passes {
        write!(line, r#","{name}":{json}"#).unwrap();
    }
    line.push('}');
    line
}

/// One read of each tile: total bytes, total seconds, the largest tile and each tile's tag.
async fn read_tiles(hub: &Hub, tiles: &[(u8, u32, u32)], tags: Option<&[String]>) -> TilePass {
    let mut pass = TilePass::default();
    for (i, (z, x, y)) in tiles.iter().enumerate() {
        let path = format!("/v1/tiles/{z}/{x}/{y}?v=2");
        let headers: Vec<(&str, &str)> = tags
            .map(|t| vec![("If-None-Match", t[i].as_str())])
            .unwrap_or_default();
        let started = Instant::now();
        let reply = http_tagged(hub, &path, &headers).await;
        pass.secs += started.elapsed().as_secs_f64();
        assert_eq!(reply.0, if tags.is_some() { 304 } else { 200 });
        pass.bytes += reply.2.len();
        pass.max_bytes = pass.max_bytes.max(reply.2.len());
        pass.tags.push(reply.1);
        pass.bodies.push(reply.2);
    }
    pass
}

#[derive(Default)]
struct TilePass {
    bytes: usize,
    secs: f64,
    max_bytes: usize,
    tags: Vec<String>,
    bodies: Vec<Vec<u8>>,
}

/// A GET returning status, ETag and body.
async fn http_tagged(hub: &Hub, path: &str, headers: &[(&str, &str)]) -> (u16, String, Vec<u8>) {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let mut head = format!(
        "GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nAuthorization: Bearer {}\r\n",
        hub.bearer
    );
    for (k, v) in headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let text = String::from_utf8_lossy(&raw[..split]).into_owned();
    let status = text[9..12].parse().unwrap();
    let tag = text
        .lines()
        .find_map(|l| {
            l.to_ascii_lowercase()
                .starts_with("etag:")
                .then(|| l[5..].trim().to_owned())
        })
        .unwrap_or_default();
    (status, tag, raw[split + 4..].to_vec())
}

/// Tile reads (v1.1): the first read, a cold start (every day's geometry cleared, as a migration
/// leaves it: the overview reads answer partial tiles without building, then every day is warmed
/// in one go, the work the background warmer spreads over its steps), the whole history at
/// the highest zoom where it fits in at most 4 tiles, and a 3 x 3 city view at z13 around a stored
/// point, each cold (built), warm (stored) and revalidated (304). Coordinates stay in memory.
/// B3b: what the phone reads in tile mode instead of the whole-history level 3: the tile summary
/// (cold, warm and 304) and today's tracks at level 3 (the newest day of the history).
async fn tile_mode_passes(hub: &Hub, reps: usize, today: &str) -> String {
    let mut out = String::from("{");
    for (name, path) in [
        ("summary", "/v1/tiles/summary".to_owned()),
        (
            "today_l3",
            format!("/v1/tracks?period=day&at={today}&level=3"),
        ),
    ] {
        let started = Instant::now();
        let (status, tag, body) = http_tagged(hub, &path, &[]).await;
        assert_eq!(status, 200, "{path}");
        let first = started.elapsed().as_secs_f64();
        let (mut warm, mut revalidate) = (f64::MAX, f64::MAX);
        for _ in 0..reps.max(1) {
            let started = Instant::now();
            http_tagged(hub, &path, &[]).await;
            warm = warm.min(started.elapsed().as_secs_f64());
            let started = Instant::now();
            let (status, _, _) = http_tagged(hub, &path, &[("If-None-Match", &tag)]).await;
            assert_eq!(status, 304, "{path}");
            revalidate = revalidate.min(started.elapsed().as_secs_f64());
        }
        eprintln!(
            "  tile mode {name}: {} B, first {first:.3} s, warm {warm:.3} s, 304 {revalidate:.3} s",
            body.len()
        );
        if out.len() > 1 {
            out.push(',');
        }
        write!(
            out,
            r#""{name}":{{"bytes":{},"first_secs":{first:.3},"warm_secs":{warm:.3},"revalidate_secs":{revalidate:.3}}}"#,
            body.len()
        )
        .unwrap();
    }
    out.push('}');
    out
}

async fn tile_passes(hub: &Hub, reps: usize, dump_dir: Option<&Path>) -> String {
    let started = Instant::now();
    let first = http_tagged(hub, "/v1/tiles/2/0/0?v=2", &[]).await;
    assert_eq!(first.0, 200);
    let first_secs = started.elapsed().as_secs_f64();
    let (min_lon, max_lon, min_lat, max_lat): (f64, f64, f64, f64) = hub
        .db()
        .query_row(
            "SELECT min(min_lon), max(max_lon), min(min_lat), max(max_lat) FROM day_bounds",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    let all = hub::store::tiles::Bounds {
        min_lon,
        max_lon,
        min_lat,
        max_lat,
    };
    // The tile ranges are counted before any cell is listed: a history spread over the world
    // would otherwise list billions of z16 cells to find the zoom.
    let cells = |z: u8| {
        let (x0, x1, y0, y1) = all.tile_range(z, 0.0);
        (x1 - x0 + 1) * (y1 - y0 + 1)
    };
    let overview_zoom = (2u8..=16).rev().find(|&z| cells(z) <= 4).unwrap_or(2);
    let overview: Vec<(u8, u32, u32)> = {
        let (x0, x1, y0, y1) = all.tile_range(overview_zoom, 0.0);
        (x0..=x1)
            .flat_map(|x| (y0..=y1).map(move |y| (overview_zoom, x as u32, y as u32)))
            .take(16)
            .collect()
    };
    let cleared = hub.db().execute("DELETE FROM day_geometry", []).unwrap();
    let partial = read_tiles(hub, &overview, None).await;
    let partial_tagged = partial.tags.iter().filter(|t| !t.is_empty()).count();
    let started = Instant::now();
    hub.warm();
    let warm_all_secs = started.elapsed().as_secs_f64();
    eprintln!(
        "  tiles cold start: {cleared} geometry rows cleared, overview read {:.3} s ({} bytes, \
         {partial_tagged} of {} tagged), warming every day {warm_all_secs:.3} s",
        partial.secs,
        partial.bytes,
        overview.len()
    );
    let cold_start = format!(
        r#""cold_start":{{"rows_cleared":{cleared},"overview_read_secs":{:.3},"overview_bytes":{},"overview_tagged":{partial_tagged},"warm_all_secs":{warm_all_secs:.3}}}"#,
        partial.secs, partial.bytes
    );
    let (lat, lon): (f64, f64) = hub
        .db()
        .query_row("SELECT lat, lon FROM points ORDER BY id LIMIT 1", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .unwrap();
    let (nx, ny) = hub::geo::tiles::normalised(lat, lon).unwrap();
    let (cx, cy) = ((nx * 8192.0) as u32, (ny * 8192.0) as u32);
    let city: Vec<(u8, u32, u32)> = (0..9)
        .map(|i| (13u8, cx + i % 3 - 1, cy + i / 3 - 1))
        .collect();
    let mut out = format!(
        r#"{{{cold_start},"first_read_secs":{first_secs:.3},"overview_zoom":{overview_zoom}"#
    );
    let street: Vec<(u8, u32, u32)> = vec![street_tile()];
    for (name, set) in [
        ("overview", &overview),
        ("city_z13_3x3", &city),
        ("street_z16", &street),
    ] {
        let sampler = Sampler::start();
        let cold = read_tiles(hub, set, None).await;
        let cold_peak = sampler.stop();
        // 9B: each tile's day list keeps the oldest day that touches it (thinned by weight, never
        // by age), and the payload stays within the segment cap.
        let mut oldest_kept = 0;
        let mut max_segments = 0;
        let mut days_listed = 0;
        for ((z, x, y), body) in set.iter().zip(&cold.bodies) {
            let decoded = hub::geo::tiles::decode_v2(body).expect("payload v2");
            max_segments = max_segments.max(decoded.segments.len());
            days_listed = days_listed.max(decoded.days.len());
            let touching = hub::store::tiles::touching(&hub.db(), *z, *x, *y).unwrap();
            if touching
                .first()
                .is_none_or(|(d, _)| decoded.days.contains(d))
            {
                oldest_kept += 1;
            }
            if let Some(dir) = dump_dir {
                let tiles_dir = dir.join("tiles");
                std::fs::create_dir_all(&tiles_dir).unwrap();
                std::fs::write(tiles_dir.join(format!("{name}-{z}-{x}-{y}.bin")), body).unwrap();
            }
        }
        let mut warm = f64::MAX;
        let mut revalidate = f64::MAX;
        for _ in 0..reps {
            warm = warm.min(read_tiles(hub, set, None).await.secs);
            revalidate = revalidate.min(read_tiles(hub, set, Some(&cold.tags)).await.secs);
        }
        eprintln!(
            "  tiles {name}: {} tiles, {:.2} MiB (largest {} B, {max_segments} segments, {days_listed} days), \
             oldest day kept in {oldest_kept} of {}, cold {:.3} s (peak RSS {cold_peak:.0} MiB), warm {warm:.3} s, 304 {revalidate:.3} s",
            set.len(),
            mib(cold.bytes),
            cold.max_bytes,
            set.len(),
            cold.secs
        );
        write!(
            out,
            r#","{name}":{{"tiles":{},"bytes":{},"max_tile_bytes":{},"max_segments":{max_segments},"max_days":{days_listed},"oldest_day_kept":{oldest_kept},"cold_secs":{:.3},"cold_peak_mib":{cold_peak:.0},"warm_secs":{warm:.3},"revalidate_secs":{revalidate:.3}}}"#,
            set.len(),
            cold.bytes,
            cold.max_bytes,
            cold.secs
        )
        .unwrap();
    }
    out.push('}');
    out
}

#[tokio::main(flavor = "multi_thread")]
async fn main() {
    let sizes: Vec<usize> = std::env::var("TRACKEX_BENCH_SIZES")
        .unwrap_or_else(|_| "100000,500000,1000000".to_owned())
        .split(',')
        .map(|s| {
            s.trim()
                .parse()
                .expect("TRACKEX_BENCH_SIZES is a comma list of numbers")
        })
        .collect();
    let out = std::env::var_os("TRACKEX_BENCH_OUT")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(
                std::env::var_os("CLEAN_DEV_BUILDS")
                    .expect("set CLEAN_DEV_BUILDS or TRACKEX_BENCH_OUT"),
            )
            .join("trackex/bench/v11")
        });
    let dump = std::env::var("TRACKEX_BENCH_DUMP").map_or(true, |v| v != "0");
    let wide = std::env::var("TRACKEX_BENCH_VARIETY").is_ok_and(|v| v == "wide");
    let reps: usize = std::env::var("TRACKEX_BENCH_REPS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(3);
    std::fs::create_dir_all(&out).unwrap();
    for size in sizes {
        let line = run_size(size, &out, dump, reps, wide).await;
        println!("{line}");
        let mut log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(out.join("hub-results.jsonl"))
            .unwrap();
        std::io::Write::write_all(&mut log, format!("{line}\n").as_bytes()).unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Issue #188: the phone input was dumped from the cold level 3 read, which may leave days out.
    #[test]
    fn bench_dumps_each_level_once_from_a_warmed_read() {
        let passes = tracks_passes(3);
        for level in 0..4u8 {
            let dumped: Vec<_> = passes.iter().filter(|p| p.1 == level && p.2).collect();
            assert_eq!(dumped.len(), 1, "level {level}");
            assert_ne!(dumped[0].0, "l3_cold");
        }
        // The cold read comes first, so the dumped level 3 read follows the warming.
        assert_eq!(passes[0].0, "l3_cold");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn bench_warms_every_read_but_the_cold_one_with_dumps_on_or_off() {
        let hub = Hub::start("v11-warming").await;
        // One day over the build budget of a request: only warming can build it.
        let points = usize::try_from(hub::api::history::SYNC_BUILD_POINTS).unwrap() + 1;
        synth::write_synthetic_history(&mut hub.db(), 1, points);
        let dumps = hub.dir.join("dumps");
        std::fs::create_dir_all(&dumps).unwrap();
        let mut level_2 = Vec::new();
        // Level 3 filtered out, then in; each with dumps off and on.
        for levels in ["2", "3,2"] {
            for dump_dir in [None, Some(dumps.as_path())] {
                hub.db().execute("DELETE FROM day_geometry", []).unwrap();
                for (name, pass, _) in tracks_reads(&hub, levels, dump_dir, 1).await {
                    let cold = name == "l3_cold";
                    assert_eq!(pass.partial_pages, usize::from(cold), "{name} of {levels}");
                    assert_eq!(pass.items, usize::from(!cold), "{name} of {levels}");
                    if name == "l2" {
                        level_2.push(pass.bytes);
                    }
                }
            }
        }
        assert_eq!(level_2.len(), 4);
        assert!(level_2.iter().all(|&bytes| bytes == level_2[0]));
    }

    #[test]
    fn bench_street_tile_holds_the_home_anchor() {
        let (z, x, y) = street_tile();
        let tile = hub::store::tiles::Bounds::of_tile(z, x, y);
        let (lat, lon) = generator::ORIGIN;
        assert_eq!(z, 16);
        assert!((tile.min_lon..tile.max_lon).contains(&lon), "{tile:?}");
        assert!((tile.min_lat..tile.max_lat).contains(&lat), "{tile:?}");
        // The anchor is off centre in its z13 parent, so a fixed middle child misses it.
        assert_eq!((x % 8, y % 8), (2, 6));
    }

    #[test]
    fn bench_reads_a_no_store_page_as_partial() {
        let partial =
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncache-control: no-store";
        assert!(is_partial(partial));
        assert!(is_partial(
            "HTTP/1.1 200 OK\r\nCache-Control: private, No-Store"
        ));
        assert!(!is_partial(
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\netag: \"ab\""
        ));
    }
}
