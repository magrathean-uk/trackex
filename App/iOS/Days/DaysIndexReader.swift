import Foundation
import TrackexCore
import TrackexUI

extension DaysModel {
    /// The whole day index in one read and one saved copy, so a new year or decade never needs a window
    /// that was not saved. Every `LocalDay` lies in it.
    static let wholeIndex = (LocalDay(year: 1, month: 1, day: 1)!, LocalDay(year: 9999, month: 12, day: 31)!)

    /// For a hub from before whole-range reads (it refuses more than 3660 days): ten-year windows from 1970
    /// through the end of next year.
    static func olderHubWindows(today: LocalDay) -> [(LocalDay, LocalDay)] {
        guard let first = LocalDay(year: 1970, month: 1, day: 1), let last = LocalDay(year: today.year + 1, month: 12, day: 31)
        else { return [] }
        return DayRangeWindows.windows(from: first, to: last)
    }
}

/// Whether the hub refused a whole-range index read (a hub from before whole-range reads), remembered for the
/// life of the app so later loads go straight to the windows.
@MainActor
final class DaysIndexRange {
    static let shared = DaysIndexRange()
    var refusesWhole = false
}

/// Reads the Days index from the history: the whole range at once, or an older hub's windows.
@MainActor
struct DaysIndexReader {
    let history: any HistoryReading
    let range: DaysIndexRange
    let today: @MainActor () -> LocalDay

    /// The whole index in one read; a hub that refuses the whole range is read in windows, concurrently, from
    /// then on for the life of the app. Nil when any part failed: a missing window would make partial records.
    func read() async -> HistoryValue<[DaySummary]>? {
        if !range.refusesWhole {
            do {
                return try await history.days(from: DaysModel.wholeIndex.0, to: DaysModel.wholeIndex.1)
            } catch HubError.rejected(let status, _, _) where status == 400 {
                range.refusesWhole = true
            } catch {
                return nil
            }
        }
        let history = history
        let windows = DaysModel.olderHubWindows(today: today())
        let parts = await withTaskGroup(of: (Int, HistoryValue<[DaySummary]>?).self) { group -> [HistoryValue<[DaySummary]>]? in
            for (offset, window) in windows.enumerated() {
                group.addTask { (offset, try? await history.days(from: window.0, to: window.1)) }
            }
            var parts: [Int: HistoryValue<[DaySummary]>] = [:]
            for await (offset, part) in group {
                guard let part else {
                    group.cancelAll()
                    return nil
                }
                parts[offset] = part
            }
            // In date order, whatever order they arrived in.
            return parts.sorted { $0.key < $1.key }.map(\.value)
        }
        return parts.map(Self.joined)
    }

    /// The saved copy of the index read `read` would make, without asking the hub; nil when any part is
    /// not saved.
    func readSaved() async -> HistoryValue<[DaySummary]>? {
        if !range.refusesWhole, let whole = await history.savedDays(from: DaysModel.wholeIndex.0, to: DaysModel.wholeIndex.1) {
            return whole
        }
        var parts: [HistoryValue<[DaySummary]>] = []
        for (start, end) in DaysModel.olderHubWindows(today: today()) {
            guard let part = await history.savedDays(from: start, to: end) else { return nil }
            parts.append(part)
        }
        return Self.joined(parts)
    }

    /// Windows' replies as one: saved when any part was, fetched when the oldest part was.
    private static func joined(_ parts: [HistoryValue<[DaySummary]>]) -> HistoryValue<[DaySummary]> {
        let cached = parts.filter { $0.origin == .cache }
        return HistoryValue(
            value: parts.flatMap(\.value), origin: cached.isEmpty ? .hub : .cache,
            fetchedAt: parts.map(\.fetchedAt).min() ?? Date(), cacheCause: cached.compactMap(\.cacheCause).first)
    }
}
