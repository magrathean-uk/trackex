//! Interface 4 vertex budget: a synthetic history of two million points split into day tracks
//! keeps the complete `GET /v1/tracks?period=all&level=3` reply, summed over every cursor page,
//! within 200,000 vertices; each page holds whole days and at most 50,000 vertices.

#[path = "support/synth.rs"]
mod synth;

use std::collections::HashSet;

use synth::*;

const POINTS: usize = 2_000_000;
const DAYS: i64 = 1000;
const BUDGET: usize = 200_000;
const PAGE_BUDGET: usize = 50_000;

#[tokio::test(flavor = "multi_thread")]
#[cfg_attr(
    debug_assertions,
    ignore = "two million points: run with --release, as the M02-T04 verify command does"
)]
async fn all_time_level_3_tracks_stay_within_the_vertex_budget() {
    let hub = Hub::start("budget").await;
    let written = write_synthetic_history(&mut hub.db(), DAYS, POINTS / DAYS as usize);
    assert_eq!(written, POINTS);
    // A read builds only a bounded number of cold days; the background warmer does the rest.
    hub.warm();

    let mut total = 0;
    let mut pages = 0;
    let mut days = HashSet::new();
    let mut cursor: Option<String> = None;
    loop {
        let path = match &cursor {
            Some(c) => format!("/v1/tracks?period=all&level=3&cursor={c}"),
            None => "/v1/tracks?period=all&level=3".to_owned(),
        };
        let page: Tracks = hub.get(&path).await.json();
        assert_eq!((page.period.as_str(), page.at.as_deref()), ("all", None));
        let vertices = page.vertices();
        assert!(!page.features.is_empty());
        assert!(
            vertices <= PAGE_BUDGET,
            "page {pages} holds {vertices} vertices"
        );
        for f in &page.features {
            assert!(
                days.insert(f.properties.date.clone()),
                "day {} split across pages",
                f.properties.date
            );
        }
        total += vertices;
        pages += 1;
        cursor = page.cursor;
        if cursor.is_none() {
            break;
        }
    }
    println!("{POINTS} points, {DAYS} days: {total} level 3 vertices over {pages} pages");
    assert_eq!(days.len(), DAYS as usize);
    assert!(pages > 1, "the reply should need several pages");
    assert!(
        total <= BUDGET,
        "{total} vertices exceed the {BUDGET} budget"
    );
}
