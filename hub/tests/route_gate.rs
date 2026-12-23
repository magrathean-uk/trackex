//! The bearer gate over the whole route table, on a plain hub and on one with managed recovery: a
//! route that is not behind it would be open to anyone on the home network.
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
