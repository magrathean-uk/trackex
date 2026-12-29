//! Evidence that two pieces of work ran at the same time: a latency bound over work that never
//! overlapped proves nothing about contention.

use std::time::{Duration, Instant};

/// When one piece of work started and finished.
pub type Span = (Instant, Instant);

/// How many of `spans` started and finished inside `window`.
pub fn within(spans: &[Span], window: Span) -> usize {
    spans
        .iter()
        .filter(|(start, end)| *start >= window.0 && *end <= window.1)
        .count()
}

/// The longest of `spans`, zero when there is none.
pub fn longest(spans: &[Span]) -> Duration {
    spans
        .iter()
        .map(|(start, end)| end.duration_since(*start))
        .max()
        .unwrap_or_default()
}

/// Schedules with no overlap count nothing, whatever their latency.
#[test]
fn only_work_inside_the_window_counts_as_overlap() {
    let t = Instant::now();
    let at = |ms| t + Duration::from_millis(ms);
    let window = (at(100), at(200));
    assert_eq!(within(&[], window), 0, "a worker that never ran");
    let apart = [(at(0), at(50)), (at(210), at(220))];
    assert_eq!(
        within(&apart, window),
        0,
        "before and after, a delayed worker"
    );
    let straddling = [(at(90), at(110)), (at(190), at(210)), (at(90), at(210))];
    assert_eq!(within(&straddling, window), 0);
    assert_eq!(within(&[(at(120), at(130))], window), 1);
}
