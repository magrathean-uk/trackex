//! How long a plain hub waits for a request body: a stalled client is let go with 408, one that
//! keeps sending is not, however slow its link, up to a limit for the whole body.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use hub::api::{ApiState, BodyDeadline};
use hub::auth::token;
use hub::store::{Store, invitations};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// 2026-06-14T11:00:00Z.
const NOW: i64 = 1_781_434_800_000;
const BATCH: &str = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[10,50]},"properties":{"timestamp":"2026-06-14T10:00:00Z","device_id":"synthetic"}}]}"#;

struct Hub {
    dir: PathBuf,
    addr: SocketAddr,
    bearer: String,
    server: tokio::task::JoinHandle<()>,
}

impl Hub {
    async fn start(tag: &str, idle: Duration, total: Duration) -> Self {
        let dir =
            std::env::temp_dir().join(format!("trackex-deadline-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("hub.sqlite");
        let code = token::new_secret();
        {
            let store = Store::open(&db).unwrap();
            invitations::insert_invitation(
                store.conn(),
                &token::sha256(code.as_bytes()),
                NOW,
                NOW + 3_600_000,
            )
            .unwrap();
        }
        let state = ApiState::with_clock(db, Arc::new(|| NOW))
            .with_body_deadline(BodyDeadline { idle, total });
        let app = hub::api::router(state);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let mut hub = Self {
            dir,
            addr,
            bearer: String::new(),
            server,
        };
        let body = format!(r#"{{"code":"{code}","device_name":"slow"}}"#);
        let mut stream = hub.open("POST", "/v1/pair", body.len()).await;
        stream.write_all(body.as_bytes()).await.unwrap();
        let reply = answer(&mut stream).await;
        let key = "\"token\":\"";
        let start = reply.find(key).unwrap_or_else(|| panic!("{reply}")) + key.len();
        let end = reply[start..].find('"').unwrap() + start;
        hub.bearer = reply[start..end].to_owned();
        hub
    }

    /// A connection with the head of a request sent and `length` bytes of body announced.
    async fn open(&self, method: &str, path: &str, length: usize) -> TcpStream {
        let mut stream = TcpStream::connect(self.addr).await.unwrap();
        let head = format!(
            "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
             Content-Type: application/json\r\nContent-Length: {length}\r\n\
             Authorization: Bearer {}\r\n\r\n",
            self.bearer
        );
        stream.write_all(head.as_bytes()).await.unwrap();
        stream
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        self.server.abort();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// The whole reply; a test that never gets one fails after ten seconds.
async fn answer(stream: &mut (impl AsyncReadExt + Unpin)) -> String {
    let mut raw = Vec::new();
    // The hub closes a connection whose body it gave up on, which can end the read with an error.
    let _ = tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut raw))
        .await
        .expect("the hub never answered");
    String::from_utf8_lossy(&raw).into_owned()
}

fn assert_timed_out(reply: &str, what: &str) {
    assert!(reply.starts_with("HTTP/1.1 408 "), "{what}: {reply}");
    assert!(
        reply.contains(r#""code":"request_timeout""#),
        "{what}: {reply}"
    );
}

#[tokio::test]
async fn a_stalled_body_is_answered_with_a_timeout() {
    let hub = Hub::start(
        "stalled",
        Duration::from_millis(300),
        Duration::from_secs(60),
    )
    .await;
    for (method, path) in [
        ("POST", "/v1/ingest/overland"),
        ("DELETE", "/v1/days/2026-06-14"),
    ] {
        let mut stream = hub.open(method, path, BATCH.len()).await;
        stream.write_all(&BATCH.as_bytes()[..20]).await.unwrap();
        assert_timed_out(&answer(&mut stream).await, path);
    }
}

#[tokio::test]
async fn a_slow_but_steady_body_is_accepted_past_the_idle_limit() {
    let idle = Duration::from_secs(2);
    let hub = Hub::start("steady", idle, Duration::from_secs(60)).await;
    let mut stream = hub.open("POST", "/v1/ingest/overland", BATCH.len()).await;
    let started = std::time::Instant::now();
    for part in BATCH.as_bytes().chunks(BATCH.len().div_ceil(6)) {
        tokio::time::sleep(Duration::from_millis(500)).await;
        stream.write_all(part).await.unwrap();
    }
    assert!(started.elapsed() > idle, "the body was not slow");
    let reply = answer(&mut stream).await;
    assert!(reply.starts_with("HTTP/1.1 200 "), "{reply}");
}

#[tokio::test]
async fn a_body_that_never_ends_meets_the_limit_for_the_whole() {
    let hub = Hub::start(
        "endless",
        Duration::from_secs(60),
        Duration::from_millis(800),
    )
    .await;
    let stream = hub.open("POST", "/v1/ingest/overland", 100_000).await;
    let (mut reader, mut writer) = stream.into_split();
    let drip = tokio::spawn(async move {
        while writer.write_all(b" ").await.is_ok() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    });
    let reply = answer(&mut reader).await;
    drip.abort();
    assert_timed_out(&reply, "a steady drip");
}
