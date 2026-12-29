//! Managed admission latency at history scale (M1). Ignored by default; run in release with
//! `cargo test --release --test recovery_scale -- --ignored --nocapture`. Synthetic data only.
//! `TRACKEX_SCALE_POINTS` (default 1,000,000) and `TRACKEX_SCALE_REVISIONS` (default 2,000)
//! size the witnessed history the requests are measured against. The history is one point a
//! minute, ending on 9 May 2026 whatever its size; the measured day, 8 May, must be full, so the
//! scale test needs at least 2,740 points.
#![cfg(unix)]

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::{ApiState, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::witness::{ProofCache, Witness};
use hub::store::{Store, invitations};
use rusqlite::{Connection, params};
use serde_json::{Value, json};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;
const DAY_MS: i64 = 86_400_000;
const READ_TARGET: Duration = Duration::from_millis(50);
const INGEST_TARGET: Duration = Duration::from_millis(200);
const MINUTE_MS: i64 = 60_000;
/// Just after the last point: where 1,000,000 one-minute points from 730 days before `NOW` end.
const HISTORY_END_MS: i64 = NOW - 730 * DAY_MS + 1_000_000 * MINUTE_MS;
const MEASURED_DAY: &str = "2026-05-08";
const MINUTES_PER_DAY: usize = 1_440;

fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

fn env_count(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(default)
}

async fn send(
    app: &axum::Router,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: String,
) -> (StatusCode, Value) {
    let mut request = Request::builder().method(method).uri(path);
    for (name, value) in headers {
        request = request.header(*name, *value);
    }
    let response = app
        .clone()
        .oneshot(request.body(Body::from(body)).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), 64 << 20)
        .await
        .unwrap();
    let value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    (status, value)
}

/// The point indices of each witnessed write: `points` in at most `revisions` equal writes, the
/// last one short. Rounding up can leave fewer writes than asked for.
fn writes(points: usize, revisions: usize) -> Vec<std::ops::Range<usize>> {
    let per_write = points.div_ceil(revisions).max(1);
    (0..points)
        .step_by(per_write)
        .map(|next| next..(next + per_write).min(points))
        .collect()
}

/// The measured day answered whole, in one page: a 200 for an empty day measures nothing.
fn assert_full_day(body: &Value) {
    let points = body["points"].as_array().map_or(0, Vec::len);
    assert_eq!(points, MINUTES_PER_DAY, "points on {MEASURED_DAY}");
    assert!(
        body["cursor"].is_null(),
        "{MEASURED_DAY} is more than a page"
    );
}

#[test]
fn reduced_fixtures_count_their_actual_writes() {
    let few = writes(10, 6);
    assert_eq!(few, [0..2, 2..4, 4..6, 6..8, 8..10]);
    assert_eq!(writes(11, 4), [0..3, 3..6, 6..9, 9..11]);
    assert_eq!(writes(3, 10).len(), 3);
    assert_eq!(writes(1_000_000, 2_000).len(), 2_000);
}

#[test]
#[should_panic(expected = "points on 2026-05-08")]
fn an_empty_measured_day_fails() {
    assert_full_day(&json!({ "date": MEASURED_DAY, "points": [], "cursor": null }));
}

fn summary(label: &str, samples: &mut [Duration]) -> Duration {
    samples.sort();
    let median = samples[samples.len() / 2];
    let max = samples[samples.len() - 1];
    println!(
        "scale: {label}: n={} median={:.1} ms max={:.1} ms",
        samples.len(),
        median.as_secs_f64() * 1e3,
        max.as_secs_f64() * 1e3
    );
    median
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "scale fixture: run in release with --ignored"]
async fn managed_requests_stay_fast_at_a_million_points() {
    let points = env_count("TRACKEX_SCALE_POINTS", 1_000_000);
    let revisions = env_count("TRACKEX_SCALE_REVISIONS", 2_000).max(1);
    let dir = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-recovery-scale-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    private_dir(&dir);
    let recovery = RecoveryConfig {
        authority: dir.join("authority"),
        journal: dir.join("journal"),
        deltas: dir.join("deltas"),
    };
    for root in [&recovery.authority, &recovery.journal, &recovery.deltas] {
        private_dir(root);
    }
    let database = recovery.journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());

    let start_ms = HISTORY_END_MS - i64::try_from(points).unwrap() * MINUTE_MS;
    let batches = writes(points, revisions);
    let invitation = token::new_secret();
    let started = Instant::now();
    {
        let mut conn = Connection::open(&database).unwrap();
        let build_cache = Arc::new(ProofCache::default());
        // A serving process proves through one cache; an uncached writer would rescan per revision.
        let mut witness = Witness::lock_cached(
            &recovery.authority,
            &recovery.journal,
            &conn,
            Arc::clone(&build_cache),
        )
        .unwrap()
        .with_records(&recovery.deltas)
        .unwrap();
        witness.enrol_fresh(&mut conn, true).unwrap();
        invitations::insert_invitation(
            &conn,
            &token::sha256(invitation.as_bytes()),
            NOW,
            NOW + 3_600_000,
        )
        .unwrap();
        // About two years of synthetic one-minute fixes, spread over `revisions` witnessed inputs.
        for batch in &batches {
            witness
                .issue(&mut conn, |tx| {
                    let mut insert = tx.prepare_cached(
                        "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                             altitude, horizontal_accuracy, speed, course, source, event,
                             synthetic, break_before, keep, import_run)
                         VALUES ('synthetic-phone', ?1, 0, ?2, ?3, ?4, NULL, 5.0, 1.5, 90.0,
                             'phone', NULL, 1, 0, 0, NULL)",
                    )?;
                    for index in batch.clone() {
                        let offset = index as i64;
                        let ts = start_ms + offset * MINUTE_MS;
                        let day = hub::store::points::day_key(ts, 0);
                        let lat = 51.0 + (offset % 10_000) as f64 * 1e-5;
                        let lon = -0.5 + (offset % 7_919) as f64 * 1e-5;
                        insert.execute(params![ts, day, lat, lon])?;
                    }
                    Ok(())
                })
                .unwrap();
        }
        assert_eq!(build_cache.full_scans(), 1, "building rescans the history");
    }
    let written = batches.len();
    println!(
        "scale: built {points} points in {written} writes ({revisions} requested) in {:.1} s",
        started.elapsed().as_secs_f64()
    );
    let stored: i64 = Connection::open(&database)
        .unwrap()
        .query_row("SELECT count(*) FROM points", [], |r| r.get(0))
        .unwrap();
    assert_eq!(usize::try_from(stored).unwrap(), points);

    let gate = RecoveryGate::new(
        database.canonicalize().unwrap(),
        RecoveryConfig {
            authority: recovery.authority.canonicalize().unwrap(),
            journal: recovery.journal.canonicalize().unwrap(),
            deltas: recovery.deltas.canonicalize().unwrap(),
        },
    );
    let started = Instant::now();
    gate.open_check().unwrap();
    println!(
        "scale: proof at start with {written} writes in the record store: {:.1} ms",
        started.elapsed().as_secs_f64() * 1e3
    );
    let app = hub::api::managed_router(
        ApiState::with_clock(database.clone(), Arc::new(|| NOW)),
        gate.clone(),
    );

    let started = Instant::now();
    let (status, body) = send(
        &app,
        "POST",
        "/v1/pair",
        &[("Trackex-Recovery", "1")],
        json!({ "code": invitation, "device_name": "synthetic scale" }).to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    println!(
        "scale: pairing after the proof at start: {:.1} ms",
        started.elapsed().as_secs_f64() * 1e3
    );
    let bearer = format!("Bearer {}", body["token"].as_str().unwrap());
    let (status, body) = send(
        &app,
        "GET",
        "/v1/history/status",
        &[("Authorization", &bearer), ("Trackex-Recovery", "1")],
        String::new(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let identity = body["identity"].as_str().unwrap().to_owned();
    let generation = body["generation"].to_string();
    let aware = [
        ("Authorization", bearer.as_str()),
        ("Trackex-Recovery", "1"),
        ("Trackex-Recovery-Id", identity.as_str()),
        ("Trackex-Restore-Generation", generation.as_str()),
    ];

    let mut status_reads = Vec::new();
    let mut day_reads = Vec::new();
    for _ in 0..20 {
        let started = Instant::now();
        let (status, body) = send(&app, "GET", "/v1/history/status", &aware, String::new()).await;
        status_reads.push(started.elapsed());
        assert_eq!(status, StatusCode::OK, "{body}");
        let started = Instant::now();
        let path = format!("/v1/days/{MEASURED_DAY}");
        let (status, body) = send(&app, "GET", &path, &aware, String::new()).await;
        day_reads.push(started.elapsed());
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_full_day(&body);
    }

    let mut ingests = Vec::new();
    for batch in 0..20 {
        let operation = format!("scale-input-{batch}");
        let mut headers = aware.to_vec();
        headers.push(("Trackex-Operation-Id", operation.as_str()));
        let locations: Vec<Value> = (0..100)
            .map(|index| {
                let seconds = batch * 100 + index;
                json!({
                    "type": "Feature",
                    "geometry": {"type": "Point", "coordinates": [-0.1276, 51.5072 + seconds as f64 * 1e-5]},
                    "properties": {
                        "timestamp": format!("2026-06-14T12:{:02}:{:02}Z", seconds / 60, seconds % 60),
                        "device_id": "synthetic-phone-live"
                    }
                })
            })
            .collect();
        let body = json!({ "locations": locations }).to_string();
        let started = Instant::now();
        let (status, response) = send(&app, "POST", "/v1/ingest/overland", &headers, body).await;
        ingests.push(started.elapsed());
        assert_eq!(status, StatusCode::OK, "{response}");
        assert_eq!(response["added"], 100);
    }

    let (verifications, full_scans) = gate.proof_counts();
    println!("scale: gate proofs {verifications}, full scans {full_scans}");
    let status_median = summary("GET /v1/history/status", &mut status_reads);
    let day_median = summary("GET /v1/days/{date}", &mut day_reads);
    let ingest_median = summary("POST /v1/ingest/overland (100 points)", &mut ingests);
    assert_eq!(full_scans, 1, "only the opening proof scans the history");
    if !cfg!(debug_assertions) {
        assert!(status_median < READ_TARGET && day_median < READ_TARGET);
        assert!(ingest_median < INGEST_TARGET);
    }

    // Deletions keep every removed key in the journal: about 1,400 keys for each of these days.
    let deleted_days = env_count("TRACKEX_SCALE_DELETED_DAYS", 30);
    {
        let mut conn = Connection::open(&database).unwrap();
        let mut witness = Witness::lock_cached(
            &recovery.authority,
            &recovery.journal,
            &conn,
            Arc::new(ProofCache::default()),
        )
        .unwrap()
        .with_records(&recovery.deltas)
        .unwrap();
        for index in 0..deleted_days {
            let day = hub::store::points::day_key(start_ms + (10 + index as i64) * DAY_MS, 0);
            witness
                .delete_day(&mut conn, &format!("scale-delete-{index}"), &day)
                .unwrap();
        }
    }
    let journal_bytes = std::fs::metadata(recovery.journal.join("journal.json"))
        .unwrap()
        .len();
    let mut after_deletions = Vec::new();
    for index in 0..20 {
        let started = Instant::now();
        let (status, body) = send(&app, "GET", "/v1/history/status", &aware, String::new()).await;
        // The first request proves the changed history in full.
        if index > 0 {
            after_deletions.push(started.elapsed());
        }
        assert_eq!(status, StatusCode::OK, "{body}");
    }
    println!("scale: journal after {deleted_days} deleted days: {journal_bytes} bytes");
    let after_median = summary("GET /v1/history/status after them", &mut after_deletions);
    if !cfg!(debug_assertions) {
        assert!(after_median < READ_TARGET);
    }
    drop(app);
    std::fs::remove_dir_all(&dir).unwrap();
}
