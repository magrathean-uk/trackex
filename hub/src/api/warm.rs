//! The background day geometry warmer: route tiles read only built day geometry and never build
//! it, so after an ingest, a deletion or a migration (the hub starting) this task rebuilds every
//! day whose geometry is missing, newest first, in bounded steps. Each step takes the store lock
//! for at most [`STEP_DAYS`] days or about [`STEP_BUDGET`], then lets requests in, so a large
//! backlog never holds the lock across a whole pass. A nudge during a pass starts another pass
//! when this one ends (a [`Notify`] permit is never lost), so a day cleared again is picked up.

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use tokio::sync::Notify;

use super::{ApiState, log_stderr};
use crate::geo::day::warm_step;

/// Most days one step looks at.
pub const STEP_DAYS: usize = 16;
/// Time after which a step stops taking further days.
pub const STEP_BUDGET: Duration = Duration::from_millis(50);
/// Pause between steps, so waiting requests take the store lock.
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

    fn take_hints(&self) -> Vec<String> {
        let mut hinted = self.hinted.lock().unwrap_or_else(PoisonError::into_inner);
        let out: Vec<String> = hinted.iter().take(STEP_DAYS).cloned().collect();
        for day in &out {
            hinted.remove(day);
        }
        out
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
            let hints = warmer.take_hints();
            let after = before.clone();
            let step = state
                .with_store(move |store| {
                    warm_step(
                        store.conn(),
                        &hints,
                        after.as_deref(),
                        STEP_DAYS,
                        STEP_BUDGET,
                    )
                })
                .await;
            match step {
                Ok(step) => match step.last {
                    Some(last) => before = Some(last),
                    None if warmer.has_hints() => {}
                    None => break,
                },
                Err(e) => {
                    log_stderr(&format!("trackex-hub: day warmer paused: {}", e.message));
                    tokio::time::sleep(ERROR_PAUSE).await;
                }
            }
            tokio::time::sleep(STEP_PAUSE).await;
        }
    }
}
