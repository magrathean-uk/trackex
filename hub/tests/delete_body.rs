//! Delete bodies that must be refused before anything changes: a `before_ms` that is `null` or
//! above the schema's maximum, and positional arrays.

#[path = "support/synth.rs"]
mod synth;

use rusqlite::Connection;
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const DAY: &str = "2026-06-14";

async fn send(hub: &Hub, method: &str, path: &str, body: &str) -> Reply {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nContent-Type: application/json\r\n\
         Authorization: Bearer {}\r\n\r\n{body}",
        body.len(),
        hub.bearer
    );
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut raw = String::new();
    stream.read_to_string(&mut raw).await.unwrap();
    let (_, body) = raw.split_once("\r\n\r\n").unwrap();
    Reply {
        status: raw[9..12].parse().unwrap(),
        etag: None,
        body: body.to_owned(),
    }
}

/// Points, tombstones, purged runs and the sum of the day generations.
fn stored(conn: &Connection) -> [i64; 4] {
    [
        "SELECT count(*) FROM points",
        "SELECT count(*) FROM deleted_keys",
        "SELECT count(*) FROM purged_run",
        "SELECT total(generation) FROM day_index",
    ]
    .map(|sql| {
        conn.query_row(&format!("SELECT CAST(({sql}) AS INTEGER)"), [], |r| {
            r.get(0)
        })
        .unwrap()
    })
}

#[tokio::test(flavor = "multi_thread")]
async fn delete_bodies_with_a_bad_cutoff_or_shape_change_nothing() {
    let hub = Hub::start("delete-body").await;
    let points: Vec<String> = (0..3)
        .map(|i| feature(&phone_point(T0 + i * 10_000, 50.0, 10.0), "d"))
        .collect();
    hub.ingest(&points).await;
    let before = stored(&hub.db());
    assert_eq!(before[0], 3);

    let day = format!("/v1/days/{DAY}");
    let circle = r#""lat":50.0,"lon":10.0,"radius_m":100"#;
    for cutoff in ["null", "9007199254740992"] {
        let body = format!(r#"{{"before_ms":{cutoff}}}"#);
        send(&hub, "DELETE", &day, &body)
            .await
            .assert_error(400, "invalid_body");
        let body = format!(r#"{{{circle},"before_ms":{cutoff}}}"#);
        send(&hub, "POST", "/v1/points/delete-area", &body)
            .await
            .assert_error(400, "invalid_body");
        assert_eq!(stored(&hub.db()), before, "{cutoff}");
    }
    send(&hub, "DELETE", &day, "[5]")
        .await
        .assert_error(400, "invalid_body");
    send(&hub, "POST", "/v1/points/delete-area", "[50.0,10.0,100]")
        .await
        .assert_error(400, "invalid_body");
    assert_eq!(stored(&hub.db()), before);

    // The greatest cutoff is accepted, and leaving it out still deletes without one.
    let body = format!(r#"{{{circle},"before_ms":9007199254740991}}"#);
    let reply = send(&hub, "POST", "/v1/points/delete-area", &body).await;
    assert_eq!(reply.body, r#"{"deleted":3}"#);
    hub.ingest(&[feature(&phone_point(T0 + 60_000, 50.0, 10.0), "d")])
        .await;
    let reply = send(&hub, "DELETE", &day, "{}").await;
    assert_eq!(reply.body, r#"{"deleted":1}"#);
}
