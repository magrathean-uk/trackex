import Foundation
import TrackexCore
import TrackexUI

extension DaysModel {
    /// Grouped once per index: a thumbnail arriving changes `thumbnails`, not `days`, and must not group again.
    var months: [DaysMonth] { monthsCache.months(of: days) }
    var isSaved: Bool { origin == .cache }

    func summary(today: LocalDay = DaysSummary.today()) -> DaysSummary {
        summaryCache.summary(of: days, today: today, calendar: .current)
    }

    /// The whole day index in one read and one saved copy, so a new year or decade never needs a window
    /// that was not saved. Every `LocalDay` lies in it.
    static let wholeIndex = (LocalDay(year: 1, month: 1, day: 1)!, LocalDay(year: 9999, month: 12, day: 31)!)

    /// For a hub from before whole-range reads (it refuses more than 3660 days): whole decades from 1970 through
    /// the decade of next year. Each window is a fixed decade, so its saved copy keeps its key when the year
    /// changes (#178); a new window appears only when next year starts a decade, and it holds no day yet.
    static func olderHubWindows(today: LocalDay) -> [(LocalDay, LocalDay)] {
        DayRangeWindows.olderHubDecades(through: today.year)
    }
}

/// The last grouping of the Days index and the index it was made from. Comparing arrays is a pointer check while
/// the index is the same storage, so a body that runs again for a thumbnail does not group, sort and hash it again.
@MainActor
final class MonthsCache {
    private var source: [DaySummary] = []
    private var cached: [DaysMonth] = []

    func months(of days: [DaySummary]) -> [DaysMonth] {
        if days != source {
            source = days
            cached = DaysMonth.groups(days)
        }
        return cached
    }
}

/// The last summary of the Days index and what it was worked out from. A redraw of the list for a thumbnail does not
/// add up, sort and walk every recorded day again; a new index, a new date or another calendar does.
@MainActor
final class SummaryCache {
    private struct Source: Equatable {
        let days: [DaySummary]
        let today: LocalDay
        let calendar: Calendar
    }

    private var cached: (source: Source, summary: DaysSummary)?

    func summary(of days: [DaySummary], today: LocalDay, calendar: Calendar) -> DaysSummary {
        let source = Source(days: days, today: today, calendar: calendar)
        if let cached, cached.source == source { return cached.summary }
        let summary = DaysSummary(days: days, today: today, calendar: calendar)
        cached = (source, summary)
        return summary
    }
}

/// Reads the Days index from the history: the whole range at once, or an older hub's windows.
@MainActor
struct DaysIndexReader {
    struct Read {
        let value: HistoryValue<[DaySummary]>?
        let windows: Bool
        /// Set when the hub's history is withheld.
        var held: HistoryHeld?
        /// Why nothing was read, when the connection or the pairing is to blame; nil for any other failure.
        var cause: HistoryCacheCause?

        init(value: HistoryValue<[DaySummary]>, windows: Bool) {
            self.value = value
            self.windows = windows
        }

        init(failed error: any Error, windows: Bool) {
            value = nil
            self.windows = windows
            held = HistoryHeld(error)
            cause = Self.cause(error)
        }

        /// A hub that answered but kept moving on during the read (`history_busy`) is catching up, not out of reach.
        private static func cause(_ error: any Error) -> HistoryCacheCause? {
            guard let error = error as? HubError else { return nil }
            switch error {
            case .server(status: _, code: "history_busy"): return .slow
            case .unreachable, .server: return .unreachable
            case .unauthorized: return .unauthorized
            case .pinMismatch: return .pinMismatch
            case .notPaired: return .notPaired
            case .rejected, .malformedReply: return nil
            }
        }
    }

    let history: any HistoryReading
    let today: @MainActor () -> LocalDay

    /// The whole index in one read; a hub that refuses the whole range is read in windows, concurrently. The
    /// refusal is not remembered past this read, so a hub updated since is asked for the whole range again at
    /// the next load (one cheap 400 at most per load against an older hub). Failed when any part did: a missing
    /// window would make partial records. `windows` says whether this read used them.
    func read() async -> Read {
        do {
            let value = try await history.days(from: DaysModel.wholeIndex.0, to: DaysModel.wholeIndex.1)
            return Read(value: value, windows: false)
        } catch HubError.rejected(let status, _, _) where status == 400 {
            // An older hub: read its windows below.
        } catch {
            return Read(failed: error, windows: false)
        }
        let history = history
        let windows = DaysModel.olderHubWindows(today: today())
        do {
            // The first window to fail ends the read: the group cancels the others as its error leaves.
            let parts = try await withThrowingTaskGroup(
                of: (Int, HistoryValue<[DaySummary]>).self, returning: [HistoryValue<[DaySummary]>].self
            ) { group in
                for (offset, window) in windows.enumerated() {
                    group.addTask { (offset, try await history.days(from: window.0, to: window.1)) }
                }
                var parts: [Int: HistoryValue<[DaySummary]>] = [:]
                for try await (offset, part) in group { parts[offset] = part }
                // In date order, whatever order they arrived in.
                return parts.sorted { $0.key < $1.key }.map(\.value)
            }
            return Read(value: Self.joined(parts), windows: true)
        } catch {
            return Read(failed: error, windows: true)
        }
    }

    /// The saved copy of the index read `read` would make, without asking the hub: the whole range, else an
    /// older hub's windows (`DayRangeWindows.savedOlderHubIndex`, shared with a Day's neighbours); nil when any
    /// part is not saved.
    func readSaved() async -> HistoryValue<[DaySummary]>? {
        if let whole = await history.savedDays(from: DaysModel.wholeIndex.0, to: DaysModel.wholeIndex.1) {
            return whole
        }
        let today = today()
        guard let parts = await DayRangeWindows.savedOlderHubIndex(today: today, through: today.year, history: history),
              !parts.isEmpty else { return nil }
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
