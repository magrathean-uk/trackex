//! Fuzz harnesses for the Trackex hub's untrusted decoders and its recovery journal.
//!
//! Every public function takes the raw input of one execution, is deterministic and keeps no
//! state between inputs (`ingest_routes` rebuilds its temp-dir hub every [`routes::HUB_LIFETIME`]
//! inputs). Caps, so that one input stays far under a second: bodies are limited by the decoders'
//! own limits (at most 1000 features, 1000 keys), the recovery chain builder stops at
//! [`recovery_chain::MAX_STEPS`] revisions and the journal property checks at 64 records.

pub mod delete;
pub mod ingest;
pub mod recovery_chain;
pub mod recovery_journal;
pub mod routes;
