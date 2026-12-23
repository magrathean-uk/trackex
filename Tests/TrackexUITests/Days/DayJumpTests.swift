import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@Suite("Go to Date")
struct DayJumpTests {
    private func days(_ dates: String...) -> [DaySummary] {
        dates.map { DaySummary(date: LocalDay($0)!, distanceMetres: 1000, durationSeconds: 600, maxSpeed: 5, pointCount: 10) }
    }

    @Test("A recorded date is itself; any other goes to the nearest one, whatever the order of the index")
    func nearest() {
        let index = days("2026-11-24", "2024-02-28", "2024-03-02", "2025-12-30")
        #expect(DayJump.nearest(to: LocalDay("2025-12-30")!, in: index) == LocalDay("2025-12-30"))
        #expect(DayJump.nearest(to: LocalDay("2026-01-02")!, in: index) == LocalDay("2025-12-30"))
        // 29 February 2024 is one day after the first and two before the second.
        #expect(DayJump.nearest(to: LocalDay("2024-02-29")!, in: index) == LocalDay("2024-02-28"))
        #expect(DayJump.nearest(to: LocalDay("2020-01-01")!, in: index) == LocalDay("2024-02-28"))
        #expect(DayJump.nearest(to: LocalDay("2030-01-01")!, in: index) == LocalDay("2026-11-24"))
    }

    @Test("Of two days as near, the newer; without days, none")
    func ties() {
        #expect(DayJump.nearest(to: LocalDay("2026-05-02")!, in: days("2026-05-01", "2026-05-03")) == LocalDay("2026-05-03"))
        #expect(DayJump.nearest(to: LocalDay("2026-05-02")!, in: []) == nil)
        #expect(DayJump.range([]) == nil)
    }

    @Test("The picker's range starts and ends on recorded days in the phone's own time zone")
    func range() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 13 * 3600))
        let range = try #require(DayJump.range(days("2026-03-02", "2024-02-29", "2025-01-01"), calendar: calendar))
        #expect(DaysSummary.today(range.lowerBound, calendar: calendar) == LocalDay("2024-02-29"))
        #expect(DaysSummary.today(range.upperBound, calendar: calendar) == LocalDay("2026-03-02"))
    }
}
