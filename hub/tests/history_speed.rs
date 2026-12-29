//! History read speed at a million points: `GET /v1/days` and `GET /v1/tracks` over a synthetic
//! history, cold (first reads after the import, which may be partial), warm, and again after one
//! more uploaded point. Prints the measured times and a hash of the reply bodies; it asserts no
//! timing, only that every reply is a 200 and every read after warming is complete. The smaller
//! tests hold the warming and paging rules in the default run.

#[path = "support/synth.rs"]
mod synth;

use std::time::Instant;

use hub::api::history::{DAYS_PER_PAGE, SYNC_BUILD_POINTS};
use hub::auth::token;
use synth::*;

const POINTS: usize = 1_000_000;
const DAYS: i64 = 2000;
const PER_DAY: usize = POINTS / DAYS as usize;

const PATHS: [&str; 4] = [
    "/v1/days?from=2020-01-01&to=2029-12-31",
    "/v1/tracks?period=all&level=3",
    "/v1/tracks?period=all&level=0",
    "/v1/tracks?period=year&at=2021&level=1",
];

/// One read of a path: every cursor page of it.
struct Walk {
    total_ms: u128,
    slowest_ms: u128,
    pages: Vec<String>,
    /// Pages answered partial: a 200 without an `ETag` (and `no-store`), cold days left out.
    partial_pages: usize,
}

/// Follows every cursor page of `first`, partial ones included.
async fn walk(hub: &Hub, first: &str) -> Walk {
    let mut walk = Walk {
        total_ms: 0,
        slowest_ms: 0,
        pages: Vec::new(),
        partial_pages: 0,
    };
    let mut cursor: Option<String> = None;
    loop {
        let path = match &cursor {
            Some(c) => format!("{first}&cursor={c}"),
            None => first.to_owned(),
        };
        let started = Instant::now();
        let reply = hub.get(&path).await;
        let ms = started.elapsed().as_millis();
        assert_eq!(reply.status, 200, "{}", reply.body);
        walk.total_ms += ms;
        walk.slowest_ms = walk.slowest_ms.max(ms);
        walk.partial_pages += usize::from(reply.etag.is_none());
        let key = "\"cursor\":\"";
        cursor = reply.body.rfind(key).map(|i| {
            let rest = &reply.body[i + key.len()..];
            rest[..rest.find('"').unwrap()].to_owned()
        });
        walk.pages.push(reply.body);
        if cursor.is_none() {
            return walk;
        }
    }
}

fn print(label: &str, path: &str, walk: &Walk) {
    let bodies = walk.pages.concat();
    let hash = token::hex(&token::sha256(bodies.as_bytes()))[..16].to_owned();
    println!(
        "{label}: {path}: {} ms over {} pages ({} partial), slowest page {} ms, body {hash}",
        walk.total_ms,
        walk.pages.len(),
        walk.partial_pages,
        walk.slowest_ms
    );
}

/// The pages of a read that must be complete: a partial page left days out, so it is not timed.
async fn complete(hub: &Hub, label: &str, path: &str) -> Vec<String> {
    let walk = walk(hub, path).await;
    assert_eq!(
        walk.partial_pages, 0,
        "{label}: {path}: a partial 200 is not a completed read"
    );
    print(label, path, &walk);
    walk.pages
}

async fn report(hub: &Hub, label: &str) -> Vec<Vec<String>> {
    let mut bodies = Vec::new();
    for path in PATHS {
        bodies.push(complete(hub, label, path).await);
    }
    bodies
}

/// `point_count` of one local day in `GET /v1/days`.
async fn day_points(hub: &Hub, date: &str) -> u64 {
    let reply = hub.get(&format!("/v1/days?from={date}&to={date}")).await;
    let days = reply.json::<Days>().days;
    assert_eq!(days.len(), 1, "{date}");
    days[0].point_count
}

#[tokio::test(flavor = "multi_thread")]
#[cfg_attr(
    debug_assertions,
    ignore = "a million points: run with --release --ignored to measure"
)]
async fn history_reads_at_a_million_points() {
    let hub = Hub::start("speed").await;
    let written = write_synthetic_history(&mut hub.db(), DAYS, PER_DAY);
    assert_eq!(written, POINTS);
    // A request builds only so many cold points, so these may be partial.
    for path in PATHS {
        print("cold", path, &walk(&hub, path).await);
    }
    hub.warm();
    let warm = report(&hub, "warm").await;
    assert!(warm[2].len() > 1, "level 0 must span pages");
    assert_eq!(report(&hub, "warm again").await, warm);
    // One more uploaded point on day 400, as during an import.
    let date = "2021-02-04";
    assert_eq!(day_points(&hub, date).await, PER_DAY as u64);
    let p = phone_point(
        1_577_836_800_000 + 400 * 86_400_000 + 4 * 3_600_000,
        47.5,
        19.0,
    );
    hub.ingest(&[feature(&p, "speed-phone")]).await;
    assert_eq!(day_points(&hub, date).await, PER_DAY as u64 + 1);
    let uploaded = report(&hub, "after one upload").await;
    assert_ne!(uploaded[0], warm[0]);
    assert_eq!(report(&hub, "warm again after it").await, uploaded);
}

/// A first level 3 read of `days` cold days, then two reads after warming.
async fn warmed_reads(days: i64, cold_partial_pages: usize) {
    let hub = Hub::start(&format!("speed-{days}")).await;
    write_synthetic_history(&mut hub.db(), days, PER_DAY);
    // Level 3 of this history is one page, so no later page builds what the first left out.
    let path = "/v1/tracks?period=all&level=3";
    let cold = walk(&hub, path).await;
    assert_eq!(cold.pages.len(), 1);
    assert_eq!(cold.partial_pages, cold_partial_pages);
    hub.warm();
    let warm = complete(&hub, "warm", path).await;
    assert_eq!(complete(&hub, "warm again", path).await, warm);
    assert_eq!(warm == cold.pages, cold_partial_pages == 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn two_hundred_cold_days_fit_one_request() {
    assert_eq!(200 * PER_DAY as i64, SYNC_BUILD_POINTS);
    warmed_reads(200, 0).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn two_hundred_and_one_cold_days_need_warming() {
    warmed_reads(201, 1).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_read_follows_every_page() {
    let hub = Hub::start("speed-pages").await;
    let days = DAYS_PER_PAGE as i64 + 1;
    write_synthetic_history(&mut hub.db(), days, 8);
    hub.warm();
    let pages = complete(&hub, "warm", PATHS[0]).await;
    assert_eq!(pages.len(), 2);
    assert_eq!(
        pages.concat().matches("\"date\":").count(),
        DAYS_PER_PAGE + 1
    );
    assert_eq!(complete(&hub, "warm again", PATHS[0]).await, pages);
}
