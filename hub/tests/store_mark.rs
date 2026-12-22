//! Issue #216: `Trackex-Store-Mark` (`<instance>.<deletions>`) on history reads and deletes lets a phone
//! notice a database restored from an older copy. A restart keeps the mark; an older copy shows a lower count.

#[path = "support/synth.rs"]
mod synth;

use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// The status and `Trackex-Store-Mark` header of one raw request.
async fn mark_of(hub: &Hub, method: &str, path: &str, body: &str) -> (u16, Option<String>) {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: {}\r\n\
         Content-Type: application/json\r\nAuthorization: Bearer {}\r\n\r\n{body}",
        body.len(),
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = String::new();
    stream.read_to_string(&mut raw).await.unwrap();
    let status = raw[9..12].parse().unwrap();
    let mark = raw.lines().take_while(|l| !l.is_empty()).find_map(|l| {
        l.to_ascii_lowercase()
            .strip_prefix("trackex-store-mark: ")
            .map(str::to_owned)
    });
    (status, mark)
}

fn split(mark: &str) -> (String, i64) {
    let (instance, deletions) = mark.split_once('.').unwrap();
    (instance.to_owned(), deletions.parse().unwrap())
}

#[tokio::test]
async fn deletes_raise_the_mark_and_reads_carry_it() {
    let hub = Hub::start("store-mark").await;
    let points: Vec<Point> = (0..3)
        .map(|i| phone_point(T0 + i * 60_000, 50.0 + i as f64 * 1e-4, 10.0))
        .collect();
    insert_direct(&mut hub.db(), &points, "fixture-phone");
    let day = points[0].timestamp[..10].to_owned();

    let (status, before) = mark_of(&hub, "GET", "/v1/days?from=2000-01-01&to=2100-01-01", "").await;
    assert_eq!(status, 200);
    let (instance, count) = split(&before.expect("days reply carries the mark"));
    assert_eq!(count, 0);

    let (status, after) = mark_of(&hub, "DELETE", &format!("/v1/days/{day}"), "").await;
    assert_eq!(status, 200);
    let (same_instance, count) = split(&after.expect("delete reply carries the mark"));
    assert_eq!(same_instance, instance);
    assert!(count >= 1, "a delete that removed points raises the count");

    for path in [
        format!("/v1/days/{day}"),
        "/v1/tracks?period=all&level=0".to_owned(),
    ] {
        let (status, mark) = mark_of(&hub, "GET", &path, "").await;
        assert_eq!(status, 200, "{path}");
        assert_eq!(
            split(&mark.unwrap_or_else(|| panic!("{path}"))),
            (instance.clone(), count)
        );
    }
    // Replies that are not history reads or deletes stay as they were.
    let (_, healthish) = mark_of(&hub, "GET", "/v1/tiles/summary", "").await;
    assert!(healthish.is_none());
}

#[tokio::test]
async fn an_older_copy_of_the_database_shows_a_lower_count() {
    let hub = Hub::start("store-mark-restore").await;
    insert_direct(
        &mut hub.db(),
        &[phone_point(T0, 50.0, 10.0)],
        "fixture-phone",
    );
    let day = phone_point(T0, 50.0, 10.0).timestamp[..10].to_owned();
    let older = hub.dir.join("older.sqlite");
    hub.db()
        .execute("VACUUM INTO ?1", [older.to_str().unwrap()])
        .unwrap();
    let (_, deleted) = mark_of(&hub, "DELETE", &format!("/v1/days/{day}"), "").await;
    let (instance, count) = split(&deleted.unwrap());
    assert!(count >= 1);
    let copy = rusqlite::Connection::open(&older).unwrap();
    let (old_instance, old_count): (String, i64) = copy
        .query_row("SELECT instance, deletions FROM store_mark", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .unwrap();
    assert_eq!(
        old_instance, instance,
        "a copy of this database keeps its instance"
    );
    assert!(old_count < count);
    // A reopened database (a restart) holds the same mark.
    let (reopened, reopened_count): (String, i64) = hub
        .db()
        .query_row("SELECT instance, deletions FROM store_mark", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .unwrap();
    assert_eq!((reopened, reopened_count), (instance, count));
}
