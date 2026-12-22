//! History read speed at a million points: `GET /v1/days` and `GET /v1/tracks` over a synthetic
//! history, cold (first read after the import) and warm, and again after one more uploaded point.
//! Prints the measured times and a hash of every reply body; it asserts no timing, only that
//! every reply is a complete 200.

#[path = "support/synth.rs"]
mod synth;

use std::time::Instant;

use hub::auth::token;
use synth::*;

const POINTS: usize = 1_000_000;
const DAYS: i64 = 2000;

/// Follows every cursor page of `first`; returns the total time, the slowest page and a hash of
/// the bodies.
async fn walk(hub: &Hub, first: &str) -> (u128, u128, String) {
    let mut bodies = String::new();
    let mut cursor: Option<String> = None;
    let (mut total, mut slowest) = (0u128, 0u128);
    loop {
        let path = match &cursor {
            Some(c) => format!("{first}&cursor={c}"),
            None => first.to_owned(),
        };
        let started = Instant::now();
        let reply = hub.get(&path).await;
        let ms = started.elapsed().as_millis();
        assert_eq!(reply.status, 200, "{}", reply.body);
        // A partial reply is also 200, but has no ETag (and is `no-store`): timing it would count
        // a page that left cold days out as a finished read.
        assert!(
            reply.etag.is_some(),
            "{path}: a partial 200 is not a completed read"
        );
        total += ms;
        slowest = slowest.max(ms);
        bodies.push_str(&reply.body);
        let key = "\"cursor\":\"";
        let next = reply.body.rfind(key).map(|i| {
            let rest = &reply.body[i + key.len()..];
            rest[..rest.find('"').unwrap()].to_owned()
        });
        match next {
            Some(c) => cursor = Some(c),
            None => break,
        }
    }
    let hash = token::hex(&token::sha256(bodies.as_bytes()))[..16].to_owned();
    (total, slowest, hash)
}

async fn report(hub: &Hub, label: &str) {
    for path in [
        "/v1/days?from=2020-01-01&to=2029-12-31",
        "/v1/tracks?period=all&level=3",
        "/v1/tracks?period=all&level=0",
        "/v1/tracks?period=year&at=2021&level=1",
    ] {
        let (total, slowest, hash) = walk(hub, path).await;
        println!(
            "{label}: {path}: {total} ms over all pages, slowest page {slowest} ms, body {hash}"
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
#[cfg_attr(
    debug_assertions,
    ignore = "a million points: run with --release --ignored to measure"
)]
async fn history_reads_at_a_million_points() {
    let hub = Hub::start("speed").await;
    let written = write_synthetic_history(&mut hub.db(), DAYS, POINTS / DAYS as usize);
    assert_eq!(written, POINTS);
    report(&hub, "cold").await;
    report(&hub, "warm").await;
    // One more uploaded point on an existing day, as during an import.
    let p = phone_point(
        1_577_836_800_000 + 400 * 86_400_000 + 4 * 3_600_000,
        47.5,
        19.0,
    );
    hub.ingest(&[feature(&p, "speed-phone")]).await;
    report(&hub, "after one upload").await;
    report(&hub, "warm again").await;
}
