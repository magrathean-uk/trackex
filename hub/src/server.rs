//! HTTP routes and server loops: plain HTTP for tests, HTTPS with the hub's pinned
//! self-signed certificate for `serve`.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use axum::{Json, Router, routing::get};
use axum_server::tls_rustls::RustlsConfig;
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

/// Serves `app` over HTTPS with `tls` on an already bound listener until `shutdown` completes,
/// then lets open requests finish for up to ten seconds.
pub async fn serve_tls<F>(
    listener: std::net::TcpListener,
    tls: Arc<rustls::ServerConfig>,
    app: Router,
    shutdown: F,
) -> std::io::Result<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    listener.set_nonblocking(true)?;
    let handle = axum_server::Handle::new();
    let stopper = handle.clone();
    tokio::spawn(async move {
        shutdown.await;
        stopper.graceful_shutdown(Some(Duration::from_secs(10)));
    });
    axum_server::from_tcp_rustls(listener, RustlsConfig::from_config(tls))?
        .handle(handle)
        .serve(app.into_make_service())
        .await
}
