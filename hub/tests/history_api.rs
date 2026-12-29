//! Interface 4 paging, parameters, cursors, bearer and `visits`: `GET /v1/days`,
//! `GET /v1/days/{date}` and `GET /v1/tracks`.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::format_utc_ms;
use synth::*;

/// 2020-01-01T06:00:00Z: 07:00 local at +01:00.
const D0: i64 = 1_577_858_400_000;
const DAY_MS: i64 = 86_400_000;

/// Two phone points 100 m apart on local day `d` after 2020-01-01, at `(lat, lon)`.
fn short_day(d: i64, lat: f64, lon: f64) -> Vec<Point> {
    let t = D0 + d * DAY_MS;
    let (lat2, lon2) = unproject(lat, lon, 100.0, 0.0);
    vec![
        phone_point(t, lat, lon),
        phone_point(t + 20_000, lat2, lon2),
    ]
}

#[tokio::test]
async fn history_days_page_by_366_with_query_bound_cursors() {
    let hub = Hub::start("days-paging").await;
    let points: Vec<Point> = (0..400).flat_map(|d| short_day(d, 47.5, 19.0)).collect();
    insert_direct(&mut hub.db(), &points, "p");

    let base = "/v1/days?from=2020-01-01&to=2021-12-31";
    let first: Days = hub.get(base).await.json();
    assert_eq!(first.days.len(), 366);
    assert_eq!(first.days[0].date, "2020-01-01");
    assert_eq!(first.days[0].point_count, 2);
    assert_eq!(first.days[0].duration_s, 20);
    assert_eq!(first.days[0].distance_m, 100.0);
    assert_eq!(first.days[0].max_speed_mps, Some(5.0));
    let cursor = first.cursor.clone().unwrap();
    let second: Days = hub.get(&format!("{base}&cursor={cursor}")).await.json();
    assert_eq!(second.days.len(), 34);
    assert_eq!(second.cursor, None);
    let dates: Vec<&String> = first
        .days
        .iter()
        .chain(&second.days)
        .map(|d| &d.date)
        .collect();
    assert!(dates.windows(2).all(|w| w[0] < w[1]));
    assert_eq!(dates.len(), 400);

    // A cursor from another query, a forged one and a malformed one are refused.
    let other = format!("/v1/days?from=2020-01-01&to=2021-12-30&cursor={cursor}");
    hub.get(&other).await.assert_error(400, "invalid_cursor");
    let forged = format!("{base}&cursor=0{}", &cursor[1..]);
    hub.get(&forged).await.assert_error(400, "invalid_cursor");
    for bad in ["", "x", "00.00", "%ff"] {
        let reply = hub.get(&format!("{base}&cursor={bad}")).await;
        let code = if bad == "%ff" {
            "invalid_query"
        } else {
            "invalid_cursor"
        };
        reply.assert_error(400, code);
    }

    // Malformed parameters.
    for query in [
        "",
        "from=2020-01-01",
        "from=2020-01-01&to=2020-02-30",
        "from=2020-1-01&to=2020-02-01",
        "from=2020-02-01&to=2020-01-31",
        "from=2020-01-01&from=2020-01-02&to=2020-03-01",
    ] {
        hub.get(&format!("/v1/days?{query}"))
            .await
            .assert_error(400, "invalid_query");
    }
    // Any span is allowed, the whole calendar included; days without points do not appear.
    let wide: Days = hub
        .get("/v1/days?from=2010-01-11&to=2020-01-18")
        .await
        .json();
    assert_eq!(wide.days.len(), 18);
    let whole: Days = hub
        .get("/v1/days?from=0001-01-01&to=9999-12-31")
        .await
        .json();
    assert_eq!(
        (whole.days.len(), whole.days[0].date.as_str()),
        (366, "2020-01-01")
    );
    assert!(whole.cursor.is_some(), "the 400 days take two pages");
    let empty: Days = hub
        .get("/v1/days?from=2030-01-01&to=2030-01-31")
        .await
        .json();
    assert_eq!((empty.days.len(), empty.cursor), (0, None));
}

#[tokio::test]
async fn history_days_reply_survives_a_failing_summary_cache_write() {
    let hub = Hub::start("days-cache-write").await;
    let points: Vec<Point> = (0..3).flat_map(|d| short_day(d, 47.5, 19.0)).collect();
    insert_direct(&mut hub.db(), &points, "p");
    // The optional cache cannot be written; the reply is still computed and returned.
    hub.db()
        .execute_batch(
            "DELETE FROM day_summary;
             CREATE TRIGGER no_summary BEFORE INSERT ON day_summary
             BEGIN SELECT RAISE(ABORT, 'summary cache is read only'); END;",
        )
        .unwrap();
    let path = "/v1/days?from=2020-01-01&to=2020-01-31";
    let reply = hub.get(path).await;
    assert_eq!(reply.status, 200, "{}", reply.body);
    let days: Days = reply.json();
    assert_eq!(days.days.len(), 3);
    assert_eq!(days.days[0].point_count, 2);
    assert_eq!(days.days[0].distance_m, 100.0);
    let stored: i64 = hub
        .db()
        .query_row("SELECT COUNT(*) FROM day_summary", [], |r| r.get(0))
        .unwrap();
    assert_eq!(stored, 0);

    // Once the cache accepts writes again the same read fills it.
    hub.db().execute_batch("DROP TRIGGER no_summary").unwrap();
    assert_eq!(hub.get(path).await.status, 200);
    let stored: i64 = hub
        .db()
        .query_row("SELECT COUNT(*) FROM day_summary", [], |r| r.get(0))
        .unwrap();
    assert_eq!(stored, 3);
}

#[tokio::test]
async fn history_day_detail_pages_by_5000_in_contract_order() {
    let hub = Hub::start("detail-paging").await;
    let mut points: Vec<Point> = (0..12_000)
        .map(|i| phone_point(D0 + i * 1000, 47.5, 19.0 + i as f64 * 1e-6))
        .collect();
    // Same instant, lower priority: listed after the phone point.
    let mut watch = phone_point(D0, 47.6, 19.0);
    watch.source = "watch".into();
    points.push(watch);
    insert_direct(&mut hub.db(), &points, "p");

    let base = "/v1/days/2020-01-01";
    let mut got = Vec::new();
    let mut cursor: Option<String> = None;
    let mut sizes = Vec::new();
    loop {
        let path = cursor
            .as_ref()
            .map_or(base.to_owned(), |c| format!("{base}?cursor={c}"));
        let page: Detail = hub.get(&path).await.json();
        assert_eq!(page.date, "2020-01-01");
        sizes.push(page.points.len());
        got.extend(page.points);
        cursor = page.cursor;
        if cursor.is_none() {
            break;
        }
    }
    assert_eq!(sizes, vec![5000, 5000, 2001]);
    assert_eq!(
        (got[0].source.as_str(), got[1].source.as_str()),
        ("phone", "watch")
    );
    assert_eq!(got[2].timestamp, format_utc_ms(D0 + 1000));
    assert!(got.windows(2).all(|w| ts_ms(&w[0]) <= ts_ms(&w[1])));

    // A cursor of another day, an unknown day and a malformed path date.
    let first: Detail = hub.get(base).await.json();
    let c = first.cursor.unwrap();
    hub.get(&format!("/v1/days/2020-01-02?cursor={c}"))
        .await
        .assert_error(400, "invalid_cursor");
    let unknown: Detail = hub.get("/v1/days/2021-05-05").await.json();
    assert_eq!((unknown.points.len(), unknown.cursor), (0, None));
    for bad in ["2020-02-30", "2020-1-1", "today"] {
        hub.get(&format!("/v1/days/{bad}"))
            .await
            .assert_error(400, "invalid_query");
    }
}

/// Every point of 2020-01-01 by following the cursor from the first page; panics on an error.
async fn whole_day(hub: &Hub) -> Vec<Point> {
    let base = "/v1/days/2020-01-01";
    let mut got = Vec::new();
    let mut cursor: Option<String> = None;
    let mut seen = std::collections::HashSet::new();
    loop {
        let path = cursor
            .as_ref()
            .map_or(base.to_owned(), |c| format!("{base}?cursor={c}"));
        let page: Detail = hub.get(&path).await.json();
        got.extend(page.points);
        cursor = page.cursor;
        match &cursor {
            None => return got,
            Some(c) => assert!(seen.insert(c.clone()), "repeated cursor {c}"),
        }
    }
}

/// Issue #8: an upload or deletion between pages moves the rows behind a day detail offset. The
/// old cursor is refused (`invalid_cursor`, which makes the phone start again) and a fresh
/// traversal returns every current point once; an unchanged day pages and tags as before.
#[tokio::test]
async fn history_day_detail_cursor_is_refused_after_the_day_changes() {
    let hub = Hub::start("detail-changed").await;
    let points: Vec<Point> = (0..6000)
        .map(|i| phone_point(D0 + i * 1000, 47.5, 19.0 + i as f64 * 1e-4))
        .collect();
    insert_direct(&mut hub.db(), &points, "p");
    let base = "/v1/days/2020-01-01";

    // Unchanged: the same cursor gives the same page and tag.
    let first: Detail = hub.get(base).await.json();
    let c = first.cursor.unwrap();
    let second = hub.get(&format!("{base}?cursor={c}")).await;
    let tag = second.etag.clone().unwrap();
    assert_eq!(second.json::<Detail>().points.len(), 1000);
    let again = hub
        .get_with(&format!("{base}?cursor={c}"), &[("If-None-Match", &tag)])
        .await;
    assert_eq!(again.status, 304);

    // An earlier point arrives after the first page.
    insert_direct(&mut hub.db(), &[phone_point(D0 + 500, 47.5, 19.0)], "p");
    hub.get(&format!("{base}?cursor={c}"))
        .await
        .assert_error(400, "invalid_cursor");
    let all = whole_day(&hub).await;
    assert_eq!(all.len(), 6001);
    let mut stamps: Vec<i64> = all.iter().map(ts_ms).collect();
    stamps.dedup();
    assert_eq!(stamps.len(), 6001);

    // A deletion before the page boundary.
    let first: Detail = hub.get(base).await.json();
    let c = first.cursor.unwrap();
    let removed = hub::api::delete::delete_area(
        &mut hub.db(),
        &hub::api::delete::Circle {
            lat: 47.5,
            lon: 19.0 + 10.0 * 1e-4,
            radius_m: 10.0,
        },
    )
    .unwrap();
    assert!(removed > 0);
    hub.get(&format!("{base}?cursor={c}"))
        .await
        .assert_error(400, "invalid_cursor");
    let all = whole_day(&hub).await;
    assert_eq!(all.len(), 6001 - removed);
    let mut stamps: Vec<i64> = all.iter().map(ts_ms).collect();
    stamps.dedup();
    assert_eq!(stamps.len(), 6001 - removed);
}

/// A page ends between points of one instant when sources share it: the next page goes on from the
/// last point in the full order (time, source priority, device, source), so none is lost or
/// repeated. With 4,998 earlier points the priority decides at the boundary; with 4,996 it falls
/// between GPX and timeline, which share a priority and a device, so only the source decides.
#[tokio::test]
async fn history_day_detail_pages_split_points_of_the_same_instant() {
    for (earlier, last_of_first_page) in [(4998, "watch"), (4996, "gpx")] {
        let hub = Hub::start(&format!("detail-ties-{earlier}")).await;
        let run: Vec<Point> = (0..earlier)
            .map(|i| phone_point(D0 + i * 1000, 47.5, 19.0))
            .collect();
        insert_direct(&mut hub.db(), &run, "p");
        let shared = D0 + 5_000_000;
        let sources = ["phone", "watch", "health", "gpx", "timeline", "overland"];
        for source in sources.iter().rev() {
            let mut p = phone_point(shared, 47.5, 19.0);
            p.source = (*source).to_owned();
            insert_direct(&mut hub.db(), &[p], "device:with:colons");
        }
        let mut later = phone_point(shared + 1000, 47.5, 19.0);
        later.source = "watch".into();
        insert_direct(&mut hub.db(), &[later], "p");

        let first: Detail = hub.get("/v1/days/2020-01-01").await.json();
        assert_eq!(first.points.len(), 5000);
        assert_eq!(
            first.points[4999].source, last_of_first_page,
            "the page splits the tie"
        );
        let want: Vec<(i64, &str)> = (0..earlier)
            .map(|i| (D0 + i * 1000, "phone"))
            .chain(sources.map(|s| (shared, s)))
            .chain([(shared + 1000, "watch")])
            .collect();
        let all = whole_day(&hub).await;
        let got: Vec<(i64, &str)> = all.iter().map(|p| (ts_ms(p), p.source.as_str())).collect();
        assert_eq!(got, want, "{earlier} earlier points");
    }
}

/// `n` phone points `step_ms` apart heading east 5 m at a time with up to 20 m of sideways
/// noise, so level 0 keeps most of them.
fn noisy_day(d: i64, n: i64, step_ms: i64, rng: &mut Rng) -> Vec<Point> {
    let t = D0 + d * DAY_MS;
    (0..n)
        .map(|i| {
            let (lat, lon) = unproject(47.5, 19.0, i as f64 * 5.0, rng.range(-20.0, 20.0));
            phone_point(t + i * step_ms, lat, lon)
        })
        .collect()
}

#[tokio::test]
async fn history_tracks_pages_hold_whole_days_within_50000_vertices() {
    let hub = Hub::start("tracks-paging").await;
    let mut rng = Rng::new(7);
    // Day 0 alone exceeds a page at level 0; days 1 to 4 hold about 18,000 vertices each.
    let mut points = noisy_day(0, 60_000, 400, &mut rng);
    for d in 1..5 {
        points.extend(noisy_day(d, 20_000, 1000, &mut rng));
    }
    insert_direct(&mut hub.db(), &points, "p");

    let base = "/v1/tracks?period=all&level=0";
    let mut pages: Vec<Vec<(String, usize)>> = Vec::new();
    let mut cursor: Option<String> = None;
    loop {
        let path = cursor
            .as_ref()
            .map_or(base.to_owned(), |c| format!("{base}&cursor={c}"));
        let page: Tracks = hub.get(&path).await.json();
        pages.push(
            page.features
                .iter()
                .map(|f| {
                    let n = f.geometry.coordinates.iter().map(Vec::len).sum();
                    (f.properties.date.clone(), n)
                })
                .collect(),
        );
        cursor = page.cursor;
        if cursor.is_none() {
            break;
        }
    }
    // Every day once, ascending; a page is one day or at most 50,000 vertices; a page ends only
    // when the next day would not fit.
    let dates: Vec<&str> = pages.iter().flatten().map(|(d, _)| d.as_str()).collect();
    assert_eq!(
        dates,
        [
            "2020-01-01",
            "2020-01-02",
            "2020-01-03",
            "2020-01-04",
            "2020-01-05"
        ]
    );
    assert_eq!(pages[0].len(), 1, "{pages:?}");
    assert!(pages[0][0].1 > 50_000, "{pages:?}");
    let sum = |p: &Vec<(String, usize)>| p.iter().map(|(_, n)| n).sum::<usize>();
    for (i, page) in pages.iter().enumerate() {
        assert!(!page.is_empty());
        assert!(page.len() == 1 || sum(page) <= 50_000, "{pages:?}");
        if let Some(next) = pages.get(i + 1) {
            assert!(sum(page) + next[0].1 > 50_000, "{pages:?}");
        }
    }
    assert!(pages.len() >= 3, "{pages:?}");

    // Level 3 draws the same days far smaller, on one page.
    let l3: Tracks = hub.get("/v1/tracks?period=all&level=3").await.json();
    assert_eq!((l3.features.len(), l3.cursor.as_deref()), (5, None));
    assert!(l3.vertices() < 1000, "{}", l3.vertices());

    // Period filters.
    let count = |t: &Tracks| t.features.len();
    let year: Tracks = hub
        .get("/v1/tracks?period=year&at=2020&level=3")
        .await
        .json();
    assert_eq!((count(&year), year.at.as_deref()), (5, Some("2020")));
    let month: Tracks = hub
        .get("/v1/tracks?period=month&at=2020-01&level=3")
        .await
        .json();
    assert_eq!(count(&month), 5);
    let none: Tracks = hub
        .get("/v1/tracks?period=month&at=2020-02&level=3")
        .await
        .json();
    assert_eq!((count(&none), none.cursor), (0, None));
    let day: Tracks = hub
        .get("/v1/tracks?period=day&at=2020-01-03&level=3")
        .await
        .json();
    assert_eq!(day.features[0].properties.date, "2020-01-03");
    assert_eq!(count(&day), 1);

    // A cursor is bound to period, at and level.
    let c = hub.get(base).await.json::<Tracks>().cursor.unwrap();
    hub.get(&format!("/v1/tracks?period=all&level=1&cursor={c}"))
        .await
        .assert_error(400, "invalid_cursor");
    for query in [
        "period=all&at=2020&level=3",
        "period=year&level=3",
        "period=year&at=20&level=3",
        "period=month&at=2020-13&level=3",
        "period=day&at=2020-02-30&level=3",
        "period=week&at=2020&level=3",
        "period=all&level=4",
        "period=all",
        "level=3",
    ] {
        hub.get(&format!("/v1/tracks?{query}"))
            .await
            .assert_error(400, "invalid_query");
    }
}

#[tokio::test]
async fn history_visits_count_distinct_days_near_both_ends() {
    let hub = Hub::start("visits").await;
    let mut points = Vec::new();
    // The same 100 m route on three days, plus a route elsewhere on day 1.
    for d in 0..3 {
        points.extend(short_day(d, 47.5, 19.0));
    }
    let mut far = short_day(1, 47.6, 19.2);
    for (i, p) in far.iter_mut().enumerate() {
        p.timestamp = format_utc_ms(D0 + DAY_MS + 3_600_000 + i as i64 * 20_000);
    }
    points.extend(far);
    // A day with only the start of the route, 30 m off: near the first vertex, not the last.
    let (lat, lon) = unproject(47.5, 19.0, -30.0, 0.0);
    let t = D0 + 5 * DAY_MS;
    points.push(phone_point(t, lat, lon));
    insert_direct(&mut hub.db(), &points, "p");

    let t: Tracks = hub.get("/v1/tracks?period=all&level=3").await.json();
    let visits: Vec<Vec<u32>> = t
        .features
        .iter()
        .map(|f| f.properties.lines.iter().map(|l| l.visits).collect())
        .collect();
    assert_eq!(visits, vec![vec![3], vec![3, 1], vec![3]]);
    assert!(
        t.features
            .iter()
            .flat_map(|f| &f.properties.lines)
            .all(|l| l.source == "phone" && l.mean_speed_mps == Some(5.0))
    );

    // A fourth visit through the ingest route changes the count on every day.
    let more: Vec<String> = short_day(10, 47.5, 19.0)
        .iter()
        .map(|p| feature(p, "p"))
        .collect();
    hub.ingest(&more).await;
    let t: Tracks = hub
        .get("/v1/tracks?period=day&at=2020-01-01&level=0")
        .await
        .json();
    assert_eq!(t.features[0].properties.lines[0].visits, 4);
}

#[tokio::test]
async fn history_routes_refuse_a_missing_bearer() {
    let hub = Hub::start("bearer").await;
    for path in [
        "/v1/days?from=2020-01-01&to=2020-01-02",
        "/v1/days/2020-01-01",
        "/v1/tracks?period=all&level=3",
        "/v1/tracks?period=nonsense",
    ] {
        hub.get_without_bearer(path)
            .await
            .assert_error(401, "unauthorized");
    }
    assert_eq!(hub.get("/v1/days/2020-01-01").await.status, 200);
}
