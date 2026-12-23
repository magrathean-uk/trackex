//! HTTP routes and server loops: plain HTTP for tests, HTTPS with the hub's pinned
//! self-signed certificate for `serve`.

use std::future::{Future, Ready};
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use axum::{Json, Router, routing::get};
use axum_server::accept::Accept;
use axum_server::tls_rustls::{RustlsAcceptor, RustlsConfig};
use hyper_util::rt::TokioTimer;
use serde::Serialize;
use tokio::net::TcpListener;

use crate::config::{self, Config};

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

/// Which source addresses a server accepts: every one, or only those `allow` returns true for.
#[derive(Clone, Copy)]
pub enum Peers {
    /// Every peer (the private-network shape, where the bind address already limits who can
    /// connect).
    All,
    /// Only peers whose address passes the check (LAN mode: `config::is_private_peer`).
    Only(fn(IpAddr) -> bool),
}

impl Peers {
    /// Who a hub with this config serves: private source addresses only in LAN mode.
    pub fn for_config(config: &Config) -> Self {
        if config.filters_peers() {
            Self::Only(config::is_private_peer)
        } else {
            Self::All
        }
    }

    /// Whether a connection from `peer` is served.
    pub fn allows(self, peer: IpAddr) -> bool {
        match self {
            Self::All => true,
            Self::Only(allow) => allow(peer),
        }
    }
}

/// Acceptor that closes a connection from a refused peer before anything else (the TLS
/// handshake included) sees it.
#[derive(Clone, Copy)]
pub struct PeerFilter {
    peers: Peers,
}

impl<S> Accept<tokio::net::TcpStream, S> for PeerFilter {
    type Stream = tokio::net::TcpStream;
    type Service = S;
    type Future = Ready<io::Result<(Self::Stream, Self::Service)>>;

    fn accept(&self, stream: tokio::net::TcpStream, service: S) -> Self::Future {
        let allowed = stream
            .peer_addr()
            .is_ok_and(|peer| self.peers.allows(peer.ip()));
        std::future::ready(if allowed {
            Ok((stream, service))
        } else {
            // Dropping the stream closes it; the server logs nothing for a refused accept.
            Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "peer outside the allowed source addresses",
            ))
        })
    }
}

/// Serves `app` over HTTPS with `tls` on an already bound listener until `shutdown` completes,
/// then lets open requests finish for up to ten seconds. Connections from peers `peers` refuses
/// are closed before the TLS handshake. Handlers see the peer address as
/// `ConnectInfo<SocketAddr>`.
pub async fn serve_tls<F>(
    listener: std::net::TcpListener,
    tls: Arc<rustls::ServerConfig>,
    peers: Peers,
    app: Router,
    shutdown: F,
) -> std::io::Result<()>
where
    F: Future<Output = ()> + Send + 'static,
{
    serve_tls_with_header_timeout(listener, tls, peers, app, shutdown, HEADER_READ_TIMEOUT).await
}

/// How long a client has, after the TLS handshake, to send the request line and headers of an
/// HTTP/1 request, counted from the end of the handshake. hyper's own default is inactive without
/// a timer, so a client that finishes the handshake and then stalls (or sends nothing) would
/// otherwise hold its connection open.
pub const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);

/// [`serve_tls`] with an explicit HTTP/1 header deadline.
pub async fn serve_tls_with_header_timeout<F>(
    listener: std::net::TcpListener,
    tls: Arc<rustls::ServerConfig>,
    peers: Peers,
    app: Router,
    shutdown: F,
    header_timeout: Duration,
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
    let acceptor =
        RustlsAcceptor::new(RustlsConfig::from_config(tls)).acceptor(PeerFilter { peers });
    // HTTP/1 only, as the hub's ALPN says: otherwise the protocol detector reads the first bytes
    // before the connection (and so its header timer) exists, and a client that finishes TLS and
    // then sends nothing is never timed out.
    let mut server = axum_server::from_tcp(listener)?
        .acceptor(acceptor)
        .handle(handle)
        .http1_only();
    server
        .http_builder()
        .http1()
        .timer(TokioTimer::new())
        .header_read_timeout(header_timeout);
    server
        .serve(app.into_make_service_with_connect_info::<SocketAddr>())
        .await
}
