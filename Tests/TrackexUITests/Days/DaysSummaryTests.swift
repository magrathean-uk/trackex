import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@Suite struct DaysSummaryTests {
    private func day(_ text: String, metres: Double = 1000, speed: Double? = 5) -> DaySummary {
        DaySummary(date: LocalDay(text)!, distanceMetres: metres, durationSeconds: 600, maxSpeed: speed, pointCount: 10)
    }

    @Test func periodsCountThisMonthAndYear() {
        let days = [day("2026-11-01", metres: 1500.4), day("2026-11-24", metres: 2000.3), day("2026-03-02"), day("2025-11-24")]
        let summary = DaysSummary(days: days, today: LocalDay("2026-11-24")!)
        #expect(summary.thisMonth.days == 2)
        #expect(abs(summary.thisMonth.metres - 3500.7) < 0.0001)
        #expect(summary.thisYear.days == 3)
    }

    @Test func currentPeriodsUseTheLocalCivilDayUnderABuddhistCalendar() throws {
        var calendar = Calendar(identifier: .buddhist)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: -3600))
        let today = DaysSummary.today(Date(timeIntervalSince1970: 0), calendar: calendar)
        let summary = DaysSummary(days: [day("1969-12-31"), day("1970-01-01")], today: today)
        #expect(summary.thisMonth.days == 1)
        #expect(summary.thisYear.days == 1)
    }

    @Test func periodCountsFollowThePreferredCalendarBoundaries() throws {
        var calendar = Calendar(identifier: .hebrew)
        calendar.timeZone = .gmt
        let days = [day("2025-09-22"), day("2025-09-23"), day("2025-10-01")]
        let today = try #require(LocalDay("2025-10-01"))
        let summary = DaysSummary(days: days, today: today, calendar: calendar)
        #expect(summary.thisMonth.days == 2)
        #expect(summary.thisYear.days == 2)
    }

    @Test func emptyIndexHasZeroPeriodsAndNoRecords() {
        let summary = DaysSummary(days: [], today: LocalDay("2026-11-24")!)
        #expect(summary.thisMonth == DaysSummary.Period(days: 0, metres: 0))
        #expect(summary.longest == nil && summary.fastest == nil && summary.streak == nil)
    }

    @Test func recordsPreferTheMostRecentTieAndSkipUnknownSpeed() {
        let days = [
            day("2026-01-01", metres: 5000, speed: 30), day("2026-02-01", metres: 5000, speed: 30),
            day("2026-03-01", metres: 100, speed: nil)
        ]
        let summary = DaysSummary(days: days, today: LocalDay("2026-11-24")!)
        #expect(summary.longest?.date == LocalDay("2026-02-01"))
        #expect(summary.fastest?.date == LocalDay("2026-02-01"))
        let unknown = DaysSummary(days: [day("2026-03-01", speed: nil)], today: LocalDay("2026-11-24")!)
        #expect(unknown.fastest == nil)
    }

    /// The longest run is the one that crosses the boundary in each case, so cutting a streak at a month or year end
    /// would leave a shorter, different winner.
    @Test func theLongestStreakCanCrossAYearEnd() {
        let days = [
            day("2025-12-30"), day("2025-12-31"), day("2026-01-01"), day("2026-01-02"), day("2026-01-03"),
            day("2026-03-28"), day("2026-03-29"), day("2026-03-30"), day("2026-03-31")
        ]
        let summary = DaysSummary(days: days, today: LocalDay("2026-11-24")!)
        #expect(summary.streak?.length == 5)
        #expect(summary.streak?.end == LocalDay("2026-01-03"))
    }

    @Test func theLongestStreakCanCrossAMonthEndAndALeapDay() {
        let days = [
            day("2026-02-26"), day("2026-02-27"), day("2026-02-28"), day("2026-03-01"), day("2026-03-02"),
            day("2024-02-28"), day("2024-02-29"), day("2024-03-01"), day("2026-05-10"), day("2026-05-11")
        ]
        let summary = DaysSummary(days: days, today: LocalDay("2026-11-24")!)
        #expect(summary.streak?.length == 5)
        #expect(summary.streak?.end == LocalDay("2026-03-02"))
        #expect(DaysSummary.next(LocalDay("2024-02-28")!) == LocalDay("2024-02-29"))
        #expect(DaysSummary.next(LocalDay("2024-02-29")!) == LocalDay("2024-03-01"))
        #expect(DaysSummary.next(LocalDay("2025-12-31")!) == LocalDay("2026-01-01"))
    }

    @Test func monthsGroupNewestFirstAndDropDuplicates() {
        let days = [day("2026-10-05"), day("2026-11-02"), day("2026-11-20"), day("2026-11-02"), day("2025-11-20")]
        let groups = DaysMonth.groups(days)
        #expect(groups.map(\.id) == ["2026-11", "2026-10", "2025-11"])
        #expect(groups[0].days.map(\.date) == [LocalDay("2026-11-20")!, LocalDay("2026-11-02")!])
    }
}
