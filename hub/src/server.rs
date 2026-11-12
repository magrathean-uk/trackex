//! HTTP routes and server loop.

use axum::{Json, Router, routing::get};
use serde::Serialize;
use tokio::net::TcpListener;

#[derive(Serialize)]
struct Health {
    status: &'static str,
}

async fn healthz() -> Json<Health> {
    Json(Health { status: "ok" })
}

/// Builds the hub's router.
pub fn router() -> Router {
    Router::new().route("/healthz", get(healthz))
}

/// Serves the hub on an already bound listener until the future is dropped or fails.
pub async fn serve(listener: TcpListener) -> std::io::Result<()> {
    axum::serve(listener, router()).await
}
