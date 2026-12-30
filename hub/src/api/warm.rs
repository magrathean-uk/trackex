//! The background day geometry warmer: route tiles read only built day geometry and never build
//! it, so after an ingest, a deletion or a migration (the hub starting) this task rebuilds every
//! day whose geometry is missing, newest first, one day at a time. A day's points are read under
//! the store lock, simplified and serialised outside it, and written back under it only when the
//! day's generation has not moved, so even a day of millions of points never holds the lock for
//! its build; requests get the lock between days. A nudge during a pass starts another pass when
//! this one ends (a [`Notify`] permit is never lost), so a day cleared again is picked up.
//!
//! A phone that is recording uploads a point or two at a time, and each one clears its whole day.
//! So a pass waits until uploads pause, for a minute at most, unless someone is looking: a read
//! that met a cold day starts it at once ([`hurry`]).
//!
//! Beside it runs the build of the `visits` index (`geo::visits`), which lives in memory and is
//! empty after every start: it reads the history a few days at a time on a connection of its own,
//! outside the store lock and, on a managed hub, outside the admission every request holds.

use std::collections::{BTreeSet, HashMap};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use tokio::sync::Notify;
use tokio::time::Instant;

use super::{ApiState, log_stderr};
use crate::geo::day::{build_levels, next_cold, write_built};
use crate::geo::visits::VisitCache;
use crate::store::StoreError;

/// Pause between days, so waiting requests take the store lock.
const STEP_PAUSE: Duration = Duration::from_millis(5);
/// Pause before trying again after the store could not be used.
const ERROR_PAUSE: Duration = Duration::from_millis(if cfg!(test) { 50 } else { 5_000 });

/// How long uploads must have paused before a pass they asked for starts.
const QUIET_PAUSE: Duration = Duration::from_secs(5);
/// The longest such a pass waits for that pause, and the shortest time between two passes that
/// nobody is waiting for.
const LONGEST_WAIT: Duration = Duration::from_secs(60);
/// Points one step of the visit index build reads, more only for a single larger day.
const INDEX_STEP_POINTS: i64 = 50_000;

/// How many times one pass tries a day again after its read or write failed.
const DAY_RETRIES: u8 = 3;

/// The warmer's shared state: started once, woken by nudges, with the days a tile read found
/// unreadable (missing days the warmer finds itself).
#[derive(Default)]
pub struct Warmer {
    started: AtomicBool,
    wake: Notify,
    hinted: Mutex<BTreeSet<String>>,
    /// Set by a read that met a cold day: the next pass does not wait for a pause.
    hurried: AtomicBool,
    /// Asks the visit index build for another round.
    index: Notify,
    /// Test counts of refused day selections and of passes that ran out of work.
    #[cfg(test)]
    refused: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    passes: std::sync::atomic::AtomicUsize,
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
        self.keep_hint(day.to_owned());
        true
    }

    /// Queues `day` (again) for a repair.
    fn keep_hint(&self, day: String) {
        self.hinted
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(day);
    }

    /// Waits, after a nudge, for the moment to start the pass: once nothing has nudged for `quiet`,
    /// and no sooner than `longest` after the pass before, but never longer than `longest`. Returns
    /// at once when a read is waiting ([`hurry`]). Nudges it takes in are served by that pass.
    async fn settle(&self, last_pass: Option<Instant>, quiet: Duration, longest: Duration) {
        let latest = Instant::now() + longest;
        let earliest = last_pass.map(|at| at + longest);
        loop {
            if self.hurried.swap(false, Ordering::SeqCst) {
                return;
            }
            let paused = (Instant::now() + quiet).min(latest);
            let at = earliest.map_or(paused, |earliest| paused.max(earliest));
            if tokio::time::timeout_at(at, self.wake.notified())
                .await
                .is_err()
            {
                return;
            }
        }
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

/// As [`ApiState::nudge_warmer`] for a read that met a cold day, so the pass starts at once.
pub(super) fn hurry(state: &ApiState, unreadable: Vec<String>) {
    if let Some(warmer) = state.warmer() {
        warmer.hurried.store(true, Ordering::SeqCst);
    }
    state.nudge_warmer(unreadable);
}

/// Asks the background to index the days whose visits changed; it starts with the warmer.
pub(super) fn index_visits(state: &ApiState) {
    if let Some(warmer) = state.warmer() {
        warmer.index.notify_one();
    }
}

/// Keeps the visit index filled: the whole history once at the start, then whatever a request found
/// too much to read itself.
async fn keep_visits_indexed(state: ApiState) {
    let Some(warmer) = state.warmer() else {
        return;
    };
    loop {
        // One ordinary use of the store first: it is open and migrated then, and a managed hub has
        // proved its history. The reads after it hold no admission. What they index stays in
        // memory and is served only by an admitted request, which compares the generation of every
        // day first.
        while state.with_store(|_| Ok(())).await.is_err() {
            tokio::time::sleep(ERROR_PAUSE).await;
        }
        if let Err(e) = index_round(&state).await {
            log_stderr(&format!("trackex-hub: indexing visits failed: {e}"));
        }
        warmer.index.notified().await;
    }
}

/// Indexes changed days until none is left, each step one short read transaction. The refresh lock
/// is let go between steps, so a request waits for one step at most.
async fn index_round(state: &ApiState) -> Result<(), String> {
    let cache = state.visit_cache();
    let database = state.inner.database.clone();
    let mut conn = tokio::task::spawn_blocking(move || super::open_reader(&database))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())?;
    loop {
        let turn = cache.exclusive().await;
        let filling = Arc::clone(&cache);
        let (used, done) = tokio::task::spawn_blocking(move || {
            let done = index_step(&mut conn, &filling);
            (conn, done)
        })
        .await
        .map_err(|e| e.to_string())?;
        drop(turn);
        conn = used;
        if done.map_err(|e| e.to_string())? {
            return Ok(());
        }
    }
}

/// One step of [`index_round`] in one snapshot; true when no changed day is left.
fn index_step(conn: &mut rusqlite::Connection, cache: &VisitCache) -> Result<bool, StoreError> {
    let tx = conn.transaction()?;
    let done = cache.index_some(&tx, INDEX_STEP_POINTS)?;
    tx.commit()?;
    Ok(done)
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
    let indexing = state.clone();
    tokio::spawn(async move { keep_visits_indexed(indexing).await });
    let mut pause = PauseLog::default();
    // The first pass finds what a migration or an unfinished pass left cold, and waits for nobody.
    let mut waits = false;
    let mut last_pass = None;
    loop {
        warmer.wake.notified().await;
        if std::mem::replace(&mut waits, true) {
            warmer.settle(last_pass, QUIET_PAUSE, LONGEST_WAIT).await;
            last_pass = Some(Instant::now());
        }
        let mut before: Option<String> = None;
        let mut tries = HashMap::new();
        loop {
            let hint = warmer.take_hint();
            let after = before.clone();
            let wanted = hint.clone();
            let next = state
                .with_store(move |store| {
                    next_cold(store.conn(), wanted.as_deref(), after.as_deref())
                })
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
                    // Nothing was selected, so the repair is still owed.
                    if let Some(day) = hint {
                        warmer.keep_hint(day);
                    }
                    #[cfg(test)]
                    warmer.refused.fetch_add(1, Ordering::SeqCst);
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
        #[cfg(test)]
        warmer.passes.fetch_add(1, Ordering::SeqCst);
    }
}

#[cfg(test)]
mod tests {
    use super::{DAY_RETRIES, PauseLog, Warmer};
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::atomic::Ordering;
    use std::time::Duration;
    use tokio::time::{Instant, timeout};

    const LONG: Duration = Duration::from_secs(3_600);

    /// A pass nobody waits for keeps its distance from the one before, and uploads that never pause
    /// put it off only up to the limit.
    #[tokio::test]
    async fn a_pass_after_uploads_waits_for_a_pause_within_its_limit() {
        let warmer = Warmer::default();
        let limit = Duration::from_millis(200);
        let started = Instant::now();
        warmer.settle(Some(started), Duration::ZERO, limit).await;
        assert!(started.elapsed() >= limit, "too soon after the last pass");

        warmer.wake.notify_one();
        let started = Instant::now();
        timeout(LONG / 60, warmer.settle(None, LONG, limit))
            .await
            .expect("the pause never came, so the limit ends the wait");
        assert!(started.elapsed() >= limit, "an upload did not put it off");
    }

    /// A tile or tracks read that met a cold day must not wait out the uploads.
    #[tokio::test]
    async fn a_read_that_met_a_cold_day_ends_the_wait() {
        let warmer = Arc::new(Warmer::default());
        let waiting = Arc::clone(&warmer);
        let pass = tokio::spawn(async move {
            waiting.settle(Some(Instant::now()), LONG, LONG).await;
        });
        tokio::task::yield_now().await;
        assert!(!pass.is_finished());
        warmer.hurried.store(true, Ordering::SeqCst);
        warmer.wake.notify_one();
        timeout(LONG / 60, pass)
            .await
            .expect("still waiting")
            .unwrap();
        assert!(!warmer.hurried.load(Ordering::SeqCst), "used up");
    }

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

    /// Issue #137: the store refuses the first selection (the file is not a database), then
    /// recovers. No second nudge arrives, the repair still completes and the warmer goes idle.
    /// Level 0 rows exist, so only the hint can lead to this day.
    #[tokio::test]
    async fn a_refused_store_step_keeps_the_repair_hint() {
        use crate::api::ApiState;
        use crate::geo::day::{rebuild_day, warm_lines};
        use crate::store::points::{NewPoint, Source, insert_point};
        use crate::store::{Store, geometry};

        let dir = std::env::temp_dir().join(format!("trackex-warm-hint-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let (ready, database) = (dir.join("ready.sqlite"), dir.join("hub.sqlite"));
        let day = "2026-06-14";
        {
            let store = Store::open(&ready).unwrap();
            for i in 0..3 {
                let point = NewPoint {
                    device_id: "d".into(),
                    ts_ms: 1_781_420_400_000 + i * 20_000,
                    utc_offset_min: 0,
                    lat: 50.0,
                    lon: 10.0 + i as f64 * 0.001,
                    altitude: None,
                    horizontal_accuracy: 5.0,
                    speed: 5.0,
                    course: -1.0,
                    source: Source::Phone,
                    event: None,
                    synthetic: false,
                    break_before: false,
                    keep: false,
                    import_run: None,
                };
                insert_point(store.conn(), &point).unwrap();
            }
            rebuild_day(store.conn(), day).unwrap();
            geometry::put(store.conn(), day, 0, "unreadable", 2).unwrap();
        }
        std::fs::write(&database, "not a database ".repeat(100)).unwrap();

        let state = ApiState::with_clock_and_warmer(database.clone(), Arc::new(|| 0));
        state.nudge_warmer(vec![day.to_owned()]);
        let warmer = state.warmer().unwrap();
        timeout(LONG / 60, async {
            while warmer.refused.load(Ordering::SeqCst) == 0 {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("the first selection was never refused");
        assert_eq!(warmer.passes.load(Ordering::SeqCst), 0);
        // Atomic, so no open ever meets a missing file and creates an empty store.
        std::fs::rename(&ready, &database).unwrap();

        timeout(LONG / 60, async {
            while warmer.passes.load(Ordering::SeqCst) == 0 {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the warmer did not become idle");
        assert!(!warmer.has_hints());
        let repaired = state
            .with_store(move |store| warm_lines(store.conn(), day, 0))
            .await
            .unwrap();
        assert_eq!(repaired.map(|lines| lines.len()), Some(1));
        let _ = std::fs::remove_dir_all(&dir);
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
