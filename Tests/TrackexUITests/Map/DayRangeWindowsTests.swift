import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@MainActor
@Suite("Day range windows")
struct DayRangeWindowsTests {
    @Test("Ranges over ten years are read in windows inside the hub's 3660-day limit")
    func windows() {
        let first = MapFixture.day("2003-05-17")
        let last = MapFixture.day("2026-11-13")
        let windows = DayRangeWindows.windows(from: first, to: last)
        #expect(windows.map { "\($0.0)...\($0.1)" } == [
            "2003-05-17...2012-12-31", "2013-01-01...2022-12-31", "2023-01-01...2026-11-13"
        ])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        for (start, end) in windows {
            let from = calendar.date(from: DateComponents(year: start.year, month: start.month, day: start.day))!
            let to = calendar.date(from: DateComponents(year: end.year, month: end.month, day: end.day))!
            #expect(calendar.dateComponents([.day], from: from, to: to).day! + 1 <= 3660)
        }
        let one = MapFixture.day("2026-11-13")
        #expect(DayRangeWindows.windows(from: one, to: one).map { "\($0.0)...\($0.1)" } == ["2026-11-13...2026-11-13"])
    }

    @Test("The pure map draws every loaded day and reads no days list (no strip bars)")
    func pureMapReadsNoDaysList() async {
        let dates = ["2024-12-31", "2025-06-01", "2026-11-13"]
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)
        await model.load()
        await model.reload()
        #expect(model.allDays.map(\.date.description) == dates)
        #expect(await history.dayCalls.isEmpty)
    }
}
