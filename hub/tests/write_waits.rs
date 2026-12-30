//! Writers that meet each other: an upload waits for another process that is writing.

#[path = "support/synth.rs"]
mod synth;

use std::sync::Arc;
use std::time::{Duration, Instant};

use synth::*;

/// Whether the store is held for longer than a bearer check takes: a request that needs it stays
/// unanswered for 500 ms. While another process writes, only a request waiting for that writer
/// holds it so long.
async fn store_is_held(hub: &Hub) -> bool {
    tokio::time::timeout(Duration::from_millis(500), hub.get("/v1/probe"))
        .await
        .is_err()
}

/// A command such as `trackex-hub invite` writes on a connection of its own. An upload that meets
/// it waits for it; it is not refused with 500, which a transaction that starts with a read would
/// be the moment it asks to write.
///
/// The writer commits only once the upload is seen waiting for it, so an upload that arrives late
/// cannot pass.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_upload_waits_for_another_writer() {
    let hub = Arc::new(Hub::start("waits-writer").await);
    let other = hub.db();
    other
        .execute_batch("BEGIN IMMEDIATE; UPDATE devices SET name = 'renamed'")
        .unwrap();
    // Without an upload the gate stays shut, although the writer holds the database.
    assert!(!store_is_held(&hub).await);
    let upload = tokio::spawn({
        let hub = Arc::clone(&hub);
        // Panics on any answer but 200.
        async move {
            hub.ingest(&[feature(&phone_point(T0, 47.0, 19.0), "probe")])
                .await;
        }
    });
    // Well inside the store's 5 s wait for another writer.
    let deadline = Instant::now() + Duration::from_secs(3);
    while !store_is_held(&hub).await {
        assert!(!upload.is_finished(), "the upload did not wait");
        assert!(Instant::now() < deadline, "the upload never met the writer");
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(!upload.is_finished(), "answered while the writer held on");
    other.execute_batch("COMMIT").unwrap();
    tokio::time::timeout(Duration::from_secs(10), upload)
        .await
        .expect("the upload never finished")
        .expect("the upload was refused");
}
