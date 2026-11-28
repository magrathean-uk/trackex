import Foundation
import TrackexCore
import TrackexUI

extension DaysModel {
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

/// Reads the Days index from the history: the whole range at once, or an older hub's windows.
@MainActor
struct DaysIndexReader {
    let history: any HistoryReading
    let today: @MainActor () -> LocalDay

    /// The whole index in one read; a hub that refuses the whole range is read in windows, concurrently. The
    /// refusal is not remembered past this read, so a hub updated since is asked for the whole range again at
    /// the next load (one cheap 400 at most per load against an older hub). Nil when any part failed: a missing
    /// window would make partial records. `windows` says whether this read used them.
    func read() async -> (value: HistoryValue<[DaySummary]>?, windows: Bool) {
        do {
            return (try await history.days(from: DaysModel.wholeIndex.0, to: DaysModel.wholeIndex.1), false)
        } catch HubError.rejected(let status, _, _) where status == 400 {
            // An older hub: read its windows below.
        } catch {
            return (nil, false)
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
        return (parts.map(Self.joined), true)
    }

    /// The saved copy of the index read `read` would make, without asking the hub: the whole range, else an
    /// older hub's windows; nil when any part is not saved. A window not saved under its own key falls back to
    /// the shorter windows earlier builds saved (they ended with the then next year, #178); one that starts after
    /// today holds no day and needs no copy.
    func readSaved() async -> HistoryValue<[DaySummary]>? {
        if let whole = await history.savedDays(from: DaysModel.wholeIndex.0, to: DaysModel.wholeIndex.1) {
            return whole
        }
        let today = today()
        var parts: [HistoryValue<[DaySummary]>] = []
        for (start, end) in DaysModel.olderHubWindows(today: today) {
            if let part = await savedWindow(from: start, to: end) {
                parts.append(part)
            } else if start > today {
                continue
            } else {
                return nil
            }
        }
        return parts.isEmpty ? nil : Self.joined(parts)
    }

    /// The window's saved copy, or the longest earlier one from the same start.
    private func savedWindow(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        if let exact = await history.savedDays(from: start, to: end) { return exact }
        for year in stride(from: end.year - 1, through: start.year, by: -1) {
            guard let legacyEnd = LocalDay(year: year, month: 12, day: 31) else { continue }
            if let part = await history.savedDays(from: start, to: legacyEnd) { return part }
        }
        return nil
    }

    /// Windows' replies as one: saved when any part was, fetched when the oldest part was.
    private static func joined(_ parts: [HistoryValue<[DaySummary]>]) -> HistoryValue<[DaySummary]> {
        let cached = parts.filter { $0.origin == .cache }
        return HistoryValue(
            value: parts.flatMap(\.value), origin: cached.isEmpty ? .hub : .cache,
            fetchedAt: parts.map(\.fetchedAt).min() ?? Date(), cacheCause: cached.compactMap(\.cacheCause).first)
    }
}
