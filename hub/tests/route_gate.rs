//! The bearer gate over the whole route table, on a plain hub and on one with managed recovery: a
//! route that is not behind it would be open to anyone on the home network. Also the import undo,
//! whose handler differs between the two.
#![cfg(unix)]

mod both;

use axum::http::StatusCode;
use both::{NOW, Served};
use hub::auth::token;

/// `template` with every parameter filled in.
fn concrete(template: &str) -> String {
    let path = template
        .replace("{date}", "2026-06-14")
        .replace("{z}/{x}/{y}", "4/8/5")
        .replace("{operation_id}", "operation-1");
    assert!(
        !path.contains('{'),
        "{template} has a parameter unknown here"
    );
    path
}

/// Every route but pairing, which has no bearer yet, and two paths no route answers.
fn gated_routes(managed: bool) -> Vec<(String, String)> {
    let table = hub::api::v1_route_list(managed);
    assert!(
        table
            .iter()
            .any(|(_, path)| *path == hub::api::ingest::WATCH_GAPS_PATH)
    );
    assert_eq!(
        table.iter().any(|(_, path)| *path == "/v1/history/status"),
        managed
    );
    let mut routes: Vec<_> = table
        .into_iter()
        .filter(|(_, path)| *path != "/v1/pair")
        .map(|(method, path)| (method.to_string(), concrete(path)))
        .collect();
    routes.push(("GET".into(), "/v1".into()));
    routes.push(("GET".into(), "/v1/probe".into()));
    routes
}

#[tokio::test]
async fn every_v1_route_refuses_a_missing_wrong_or_revoked_bearer() {
    for managed in [false, true] {
        let hub = Served::start("gate", managed).await;
        let refused = |reply: both::Reply, what: String| {
            assert_eq!(
                reply.status,
                StatusCode::UNAUTHORIZED,
                "{what}: {}",
                reply.body
            );
            assert!(
                reply.body.contains(r#""code":"unauthorized""#),
                "{what}: {}",
                reply.body
            );
        };
        let wrong = format!("Bearer {}", token::new_secret());
        for (method, path) in gated_routes(managed) {
            for authorization in [None, Some(wrong.as_str())] {
                let reply = hub.send(&method, &path, authorization, &[], "").await;
                refused(reply, format!("managed {managed} {method} {path}"));
            }
        }
        // The same bearer works before the revocation, so the refusals below are its doing.
        let known = hub
            .call("GET", "/v1/days?from=2026-06-01&to=2026-06-30", &[], "")
            .await;
        assert_eq!(known.status, StatusCode::OK, "{}", known.body);
        hub.db()
            .execute("UPDATE devices SET revoked_ms = ?1", [NOW])
            .unwrap();
        for (method, path) in gated_routes(managed) {
            let reply = hub.call(&method, &path, &[], "").await;
            refused(reply, format!("managed {managed} revoked {method} {path}"));
        }
    }
}

/// One import undo naming a present key twice, a key of another run and an absent key, then sent
/// again: both routers give the same counts and leave the same rows, and the managed one keeps the
/// receipt. Synthetic points only.
#[tokio::test]
async fn delete_keys_counts_present_absent_and_repeated_keys_on_both_routers() {
    const T: i64 = 1_781_420_400_000; // 2026-06-14T07:00:00Z
    const PATH: &str = "/v1/points/delete-keys";
    let features: Vec<String> = [
        ("07:00:00", "run-1"),
        ("07:00:20", "run-1"),
        ("07:00:40", "run-1"),
        ("07:01:00", "run-2"),
    ]
    .iter()
    .enumerate()
    .map(|(i, (time, run))| {
        format!(
            r#"{{"type":"Feature","geometry":{{"type":"Point","coordinates":[{},50.0]}},"properties":{{"timestamp":"2026-06-14T{time}Z","device_id":"phone-1","trackex_source":"gpx","trackex_import_run":"{run}"}}}}"#,
            10.0 + i as f64 * 0.0005
        )
    })
    .collect();
    let batch = format!(r#"{{"locations":[{}]}}"#, features.join(","));
    let undo = r#"{"source":"gpx","run":"run-1","timestamps":["2026-06-14T07:00:00Z","2026-06-14T07:00:00Z","2026-06-14T07:01:00Z","2026-06-14T07:10:00Z"]}"#;
    let json = |reply: &both::Reply| -> serde_json::Value {
        assert_eq!(reply.status, StatusCode::OK, "{}", reply.body);
        serde_json::from_str(&reply.body).unwrap()
    };

    for managed in [false, true] {
        let hub = Served::start("undo", managed).await;
        // A plain hub ignores the operation ID.
        let operation = |id| [("Trackex-Operation-Id", id)];
        json(
            &hub.call("POST", "/v1/ingest/overland", &operation("input-1"), &batch)
                .await,
        );
        // Cached geometry for the undo to clear.
        json(
            &hub.call(
                "GET",
                "/v1/tracks?period=day&at=2026-06-14&level=0",
                &[],
                "",
            )
            .await,
        );
        let db = hub.db();
        let number = |sql: &str| -> i64 { db.query_row(sql, [], |r| r.get(0)).unwrap() };
        let geometry = "SELECT count(*) FROM day_geometry WHERE day = '2026-06-14'";
        assert!(number(geometry) > 0, "managed {managed}");

        let first = json(&hub.call("POST", PATH, &operation("undo-1"), undo).await);
        let expected = if managed {
            serde_json::json!({
                "deleted": 1,
                "kept": 1,
                "receipt_id": "undo-1",
                "applied_revision": 2,
                "suppressed": 2,
            })
        } else {
            serde_json::json!({"deleted": 1, "kept": 1})
        };
        assert_eq!(first, expected, "managed {managed}");
        assert_eq!(number(geometry), 0, "managed {managed}");

        let again = json(&hub.call("POST", PATH, &operation("undo-1"), undo).await);
        if managed {
            // The same operation ID is answered from the stored receipt.
            assert_eq!(again, first);
            let later = json(&hub.call("POST", PATH, &operation("undo-2"), undo).await);
            assert_eq!(
                serde_json::json!([later["deleted"], later["kept"], later["suppressed"]]),
                serde_json::json!([0, 1, 0])
            );
            let receipt = json(
                &hub.call("GET", "/v1/history/deletions/undo-1", &[], "")
                    .await,
            );
            assert_eq!(
                serde_json::json!([receipt["removed"], receipt["suppressed"], receipt["kept"]]),
                serde_json::json!([1, 2, 1])
            );
        } else {
            assert_eq!(again, serde_json::json!({"deleted": 0, "kept": 1}));
        }

        assert_eq!(number("SELECT count(*) FROM points"), 3);
        assert_eq!(number("SELECT count(*) FROM deleted_keys"), 2);
        assert_eq!(
            number("SELECT count(*) FROM points WHERE break_before = 1"),
            1
        );
        assert_eq!(
            number("SELECT ts_ms FROM points WHERE break_before = 1"),
            T + 20_000
        );
    }
}
