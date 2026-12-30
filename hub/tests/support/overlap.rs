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
