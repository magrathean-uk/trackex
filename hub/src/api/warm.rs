//! The background day geometry warmer: route tiles read only built day geometry and never build
//! it, so after an ingest, a deletion or a migration (the hub starting) this task rebuilds every
//! day whose geometry is missing, newest first, one day at a time. A day's points are read under
//! the store lock, simplified and serialised outside it, and written back under it only when the
//! day's generation has not moved, so even a day of millions of points never holds the lock for
//! its build; requests get the lock between days. A nudge during a pass starts another pass when
//! this one ends (a [`Notify`] permit is never lost), so a day cleared again is picked up.

use std::collections::{BTreeSet, HashMap};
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

/// How many times one pass tries a day again after its read or write failed.
const DAY_RETRIES: u8 = 3;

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

    /// Queues `day` to be tried again first, unless this pass already tried it [`DAY_RETRIES`]
    /// more times; a transient failure must not leave the day cold until traffic nudges again.
    fn retry_later(&self, tries: &mut HashMap<String, u8>, day: &str) -> bool {
        let tried = tries.entry(day.to_owned()).or_default();
        if *tried >= DAY_RETRIES {
            return false;
        }
        *tried += 1;
        self.hinted
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(day.to_owned());
        true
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

/// Whether the warmer has logged that it is paused: once per hold (a managed hub holding its
/// history refuses every store step, retried every [`ERROR_PAUSE`]), then once when it resumes.
#[derive(Default)]
struct PauseLog {
    paused: bool,
}

impl PauseLog {
    /// The line to log for a refused store step, if any.
    fn refused(&mut self, message: &str) -> Option<String> {
        (!std::mem::replace(&mut self.paused, true))
            .then(|| format!("trackex-hub: day warmer paused: {message}"))
    }

    /// The line to log for a store step that went through, if any.
    fn admitted(&mut self) -> Option<&'static str> {
        std::mem::take(&mut self.paused).then_some("trackex-hub: day warmer resumed")
    }
}

async fn run(state: ApiState) {
    let Some(warmer) = state.warmer() else {
        return;
    };
    let mut pause = PauseLog::default();
    loop {
        warmer.wake.notified().await;
        let mut before: Option<String> = None;
        let mut tries = HashMap::new();
        loop {
            let hint = warmer.take_hint();
            let after = before.clone();
            let next = state
                .with_store(move |store| next_cold(store.conn(), hint.as_deref(), after.as_deref()))
                .await;
            if next.is_ok()
                && let Some(line) = pause.admitted()
            {
                log_stderr(line);
            }
            let next = match next {
                Ok(Some(next)) => next,
                Ok(None) if warmer.has_hints() => continue,
                Ok(None) => break,
                Err(e) => {
                    if let Some(line) = pause.refused(&e.message) {
                        log_stderr(&line);
                    }
                    tokio::time::sleep(ERROR_PAUSE).await;
                    continue;
                }
            };
            if !next.hinted {
                before = Some(next.day.clone());
            }
            let mut transient = next.read.is_none();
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
                            transient = true;
                        }
                    }
                    Err(_) => log_stderr("trackex-hub: warming a day failed: build task"),
                }
            }
            if transient && warmer.retry_later(&mut tries, &next.day) {
                tokio::time::sleep(ERROR_PAUSE).await;
                continue;
            }
            tokio::time::sleep(STEP_PAUSE).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{DAY_RETRIES, PauseLog, Warmer};
    use std::collections::HashMap;

    /// Review residual: a day whose read or write failed is queued first again, a bounded number
    /// of times a pass, instead of staying cold until another request nudges the warmer.
    #[test]
    fn a_failed_day_is_tried_again_a_bounded_number_of_times() {
        let warmer = Warmer::default();
        let mut tries = HashMap::new();
        for _ in 0..DAY_RETRIES {
            assert!(warmer.retry_later(&mut tries, "2026-06-14"));
            assert_eq!(warmer.take_hint().as_deref(), Some("2026-06-14"));
        }
        assert!(!warmer.retry_later(&mut tries, "2026-06-14"));
        assert!(!warmer.has_hints());
        assert!(
            warmer.retry_later(&mut tries, "2026-06-13"),
            "another day has its own budget"
        );
    }

    /// A held history logs the pause once, not every retry, and the resumption once.
    #[test]
    fn warmer_logs_a_pause_once_per_hold() {
        let mut pause = PauseLog::default();
        assert_eq!(pause.admitted(), None);
        assert!(pause.refused("history held").is_some());
        for _ in 0..3 {
            assert_eq!(pause.refused("history held"), None);
        }
        assert_eq!(pause.admitted(), Some("trackex-hub: day warmer resumed"));
        assert_eq!(pause.admitted(), None);
        assert!(pause.refused("history held").is_some());
    }
}
