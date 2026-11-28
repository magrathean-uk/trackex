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

    /// An older hub's index windows (it refuses more than 3660 days): whole decades from 1970 through the decade
    /// of `year + 1`. Each is a fixed decade, so a saved copy keeps its key when the year changes (#178).
    public static func olderHubDecades(through year: Int) -> [(LocalDay, LocalDay)] {
        let decadeEnd = 1970 + ((year + 1 - 1970) / 10) * 10 + 9
        guard let first = LocalDay(year: 1970, month: 1, day: 1), let last = LocalDay(year: decadeEnd, month: 12, day: 31)
        else { return [] }
        return windows(from: first, to: last)
    }

    /// An older hub's saved index, window by window, without asking the hub (#178): each fixed decade's saved copy,
    /// or else the longest shorter one from the same start that earlier builds saved (Days ended its last window
    /// with the then next year, a Day's neighbours with the then current year). A window starting after `today`
    /// holds no day and needs no copy. Nil when any other window has none.
    public static func savedOlderHubIndex(
        today: LocalDay, through year: Int, history: any HistoryReading
    ) async -> [HistoryValue<[DaySummary]>]? {
        var parts: [HistoryValue<[DaySummary]>] = []
        for (start, end) in olderHubDecades(through: year) {
            if let part = await savedWindow(from: start, to: end, history: history) {
                parts.append(part)
            } else if start <= today {
                return nil
            }
        }
        return parts
    }

    private static func savedWindow(
        from start: LocalDay, to end: LocalDay, history: any HistoryReading
    ) async -> HistoryValue<[DaySummary]>? {
        if let exact = await history.savedDays(from: start, to: end) { return exact }
        for year in stride(from: end.year - 1, through: start.year, by: -1) {
            guard let shorter = LocalDay(year: year, month: 12, day: 31) else { continue }
            if let part = await history.savedDays(from: start, to: shorter) { return part }
        }
        return nil
    }
}
