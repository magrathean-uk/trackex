//! The background day geometry warmer: route tiles read only built day geometry and never build
//! it, so after an ingest, a deletion or a migration (the hub starting) this task rebuilds every
//! day whose geometry is missing, newest first, one day at a time. A day's points are read under
//! the store lock, simplified and serialised outside it, and written back under it only when the
//! day's generation has not moved, so even a day of millions of points never holds the lock for
//! its build; requests get the lock between days. A nudge during a pass starts another pass when
//! this one ends (a [`Notify`] permit is never lost), so a day cleared again is picked up.

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use tokio::sync::Notify;

use super::{ApiState, log_stderr};
use crate::geo::day::{build_levels, next_cold, write_built};

/// Pause between days, so waiting requests take the store lock.
const STEP_PAUSE: Duration = Duration::from_millis(5);
/// Pause before trying again after the store could not be used.
const ERROR_PAUSE: Duration = Duration::from_secs(5);

/// The warmer's shared state: started once, woken by nudges, with the days a tile read found
/// unreadable (missing days the warmer finds itself).
#[derive(Default)]
pub struct Warmer {
    started: AtomicBool,
    wake: Notify,
    hinted: Mutex<BTreeSet<String>>,
}

impl Warmer {
    fn has_hints(&self) -> bool {
        !self
            .hinted
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_empty()
    }

    fn take_hint(&self) -> Option<String> {
        self.hinted
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pop_first()
    }
}

/// Starts the warmer of `state` on the current Tokio runtime if it is not running, and asks it
/// for a pass; `unreadable` days are rebuilt first.
pub(super) fn nudge(state: &ApiState, warmer: &Warmer, unreadable: Vec<String>) {
    if !unreadable.is_empty() {
        warmer
            .hinted
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .extend(unreadable);
    }
    if !warmer.started.swap(true, Ordering::SeqCst) {
        let state = state.clone();
        tokio::spawn(async move { run(state).await });
    }
    warmer.wake.notify_one();
}

async fn run(state: ApiState) {
    let Some(warmer) = state.warmer() else {
        return;
    };
    loop {
        warmer.wake.notified().await;
        let mut before: Option<String> = None;
        loop {
            let hint = warmer.take_hint();
            let after = before.clone();
            let next = state
                .with_store(move |store| next_cold(store.conn(), hint.as_deref(), after.as_deref()))
                .await;
            let next = match next {
                Ok(Some(next)) => next,
                Ok(None) if warmer.has_hints() => continue,
                Ok(None) => break,
                Err(e) => {
                    log_stderr(&format!("trackex-hub: day warmer paused: {}", e.message));
                    tokio::time::sleep(ERROR_PAUSE).await;
                    continue;
                }
            };
            if !next.hinted {
                before = Some(next.day.clone());
            }
            if let Some(read) = next.read {
                match tokio::task::spawn_blocking(move || build_levels(read)).await {
                    Ok(built) => {
                        let wrote = state
                            .with_store(move |store| write_built(store.conn(), &built))
                            .await;
                        if let Err(e) = wrote {
                            log_stderr(&format!(
                                "trackex-hub: warming a day failed: {}",
                                e.message
                            ));
                        }
                    }
                    Err(_) => log_stderr("trackex-hub: warming a day failed: build task"),
                }
            }
            tokio::time::sleep(STEP_PAUSE).await;
        }
    }
}
