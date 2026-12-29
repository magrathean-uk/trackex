import Foundation
import TrackexCore

extension DayModel {
    /// Finds the neighbouring recorded days from the same whole-range query used by Days.
    /// Show saved neighbours first, including on older hubs that use bounded windows.
    public func loadNeighbours() async {
        // One Gregorian date for the range and for the windows that must be saved, whatever calendar the phone uses.
        let today = today()
        let lastYear = max(day.year, today.year)
        guard let first = LocalDay("0001-01-01"), let last = LocalDay("9999-12-31"),
              let start = LocalDay(year: min(1970, day.year), month: 1, day: 1),
              let end = LocalDay(year: lastYear, month: 12, day: 31)
        else { return }
        // The fixed decades Days saves an older hub's index under (#178), so the saved neighbours are found offline
        // after a new year; a day before 1970 needs the earlier windows as well.
        let windows = day.year >= 1970 ? DayRangeWindows.olderHubDecades(through: lastYear)
            : DayRangeWindows.windows(from: start, to: end)
        let saved: [DaySummary]?
        if let whole = await history.savedDays(from: first, to: last) {
            saved = whole.value
        } else if day.year >= 1970 {
            // The same lookup as Days, including the shorter windows build 17 saved (#178).
            saved = await DayRangeWindows.savedOlderHubIndex(
                today: today, through: lastYear, history: history)?.flatMap(\.value)
        } else {
            saved = await neighbourIndex(in: windows) { await history.savedDays(from: $0, to: $1) }
        }
        guard !Task.isCancelled else { return }
        if let saved { setNeighbours(saved) }

        if let whole = try? await history.days(from: first, to: last) {
            setNeighbours(whole.value)
            return
        }
        guard !Task.isCancelled else { return }
        let index = await neighbourIndex(in: windows) { try? await history.days(from: $0, to: $1) }
        guard !Task.isCancelled else { return }
        setNeighbours(index ?? saved ?? [])
        if index == nil, saved == nil { neighboursMissing = true }
    }

    /// Reads the neighbours again once a read brought the day back after a hold or a failure that left it without.
    func recoverNeighbours() async {
        guard neighboursMissing, phase == .ready, cacheCause != .recoveryHeld, !refreshFailed, !Task.isCancelled else { return }
        await loadNeighbours()
    }

    func neighbourIndex(
        in windows: [(LocalDay, LocalDay)],
        read: (LocalDay, LocalDay) async -> HistoryValue<[DaySummary]>?
    ) async -> [DaySummary]? {
        var index: [DaySummary] = []
        for (from, to) in windows {
            guard let value = await read(from, to) else { return nil }
            index += value.value
        }
        return index
    }

    func setNeighbours(_ index: [DaySummary]) {
        guard cacheCause != .recoveryHeld else { return dropNeighbours() }
        neighboursMissing = false
        let withHistory = index.filter { $0.pointCount > 0 }.map(\.date)
        let neighbours = DayNeighbours.around(day, in: withHistory)
        previousDay = neighbours.previous
        nextDay = neighbours.next
    }

    /// A held history names no other day either; they are read again when the hold ends.
    func dropNeighbours() {
        (previousDay, nextDay) = (nil, nil)
        neighboursMissing = true
    }
}
