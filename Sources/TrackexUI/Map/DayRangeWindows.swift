import Foundation
import TrackexCore

/// The hub answers a days list for at most 3660 days, so longer ranges are read in windows.
public enum DayRangeWindows {
    /// Splits `first...last` into windows of at most ten calendar years (at most 3653 days).
    public static func windows(from first: LocalDay, to last: LocalDay) -> [(LocalDay, LocalDay)] {
        var result: [(LocalDay, LocalDay)] = []
        var start = first
        while start <= last {
            let decadeEnd = LocalDay(year: start.year + 9, month: 12, day: 31) ?? last
            result.append((start, min(decadeEnd, last)))
            guard let next = LocalDay(year: start.year + 10, month: 1, day: 1) else { break }
            start = next
        }
        return result
    }
}
