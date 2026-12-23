//! Interface 4 vertex budget: a synthetic history of two million points split into day tracks
//! keeps the complete `GET /v1/tracks?period=all&level=3` reply, summed over every cursor page,
//! within 200,000 vertices; each page holds whole days and at most 50,000 vertices. The full
//! history needs a release build (`cargo test --release --test tracks_budget`); a smaller one of
//! the same days is held to the same vertices per day in every build, so a change that keeps more
//! vertices is noticed by the ordinary tests.

#[path = "support/synth.rs"]
mod synth;

use std::collections::HashSet;

use synth::*;

const POINTS: usize = 2_000_000;
const DAYS: i64 = 1000;
const BUDGET: usize = 200_000;
const PAGE_BUDGET: usize = 50_000;
/// Days of the smaller history, each with as many points as a day of the full one.
const FEW_DAYS: i64 = 20;

#[tokio::test(flavor = "multi_thread")]
#[cfg_attr(debug_assertions, ignore = "two million points: run with --release")]
async fn all_time_level_3_tracks_stay_within_the_vertex_budget() {
    let (total, pages) = all_time_level_3_vertices("budget", DAYS).await;
    assert!(pages > 1, "the reply should need several pages");
    assert!(
        total <= BUDGET,
        "{total} vertices exceed the {BUDGET} budget"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_few_days_stay_within_their_share_of_the_vertex_budget() {
    let (total, _) = all_time_level_3_vertices("budget-share", FEW_DAYS).await;
    let share = BUDGET / DAYS as usize * FEW_DAYS as usize;
    assert!(
        total <= share,
        "{total} vertices exceed the {share} that {FEW_DAYS} of {DAYS} days may take"
    );
}

/// The vertices and pages of the complete all-time level 3 reply over a synthetic history of
/// `days_written` days, checking every page on the way.
async fn all_time_level_3_vertices(tag: &str, days_written: i64) -> (usize, usize) {
    let hub = Hub::start(tag).await;
    let per_day = POINTS / DAYS as usize;
    let written = write_synthetic_history(&mut hub.db(), days_written, per_day);
    assert_eq!(written, per_day * days_written as usize);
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
    println!("{written} points, {days_written} days: {total} level 3 vertices, {pages} pages");
    assert_eq!(days.len(), days_written as usize);
    (total, pages)
}
