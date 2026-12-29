import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// Day's arrows with an older hub that cannot be reached: which saved windows must exist, and whether the neighbours
/// are asked for again, follow today's Gregorian date, whatever calendar the phone uses.
@MainActor
@Suite("Day neighbour recovery")
struct DayNeighbourRecoveryTests {
    nonisolated static let calendars: [Calendar.Identifier] = [.gregorian, .buddhist, .islamicCivil]

    private let day = LocalDay("2029-06-15")!
    private let previous = LocalDay("2003-05-01")!
    private let next = LocalDay("2029-12-30")!
    /// The first moment of 2030 in UTC, still 2029 to the west of it.
    private let newYear = Date(timeIntervalSince1970: 1_893_456_000)

    private func make(
        _ identifier: Calendar.Identifier, hoursFromGMT: Int = 0, days: [LocalDay]
    ) async throws -> (model: DayModel, history: ChartsHistory) {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: hoursFromGMT * 3600))
        let (phoneCalendar, now) = (calendar, newYear)
        let history = ChartsHistory(points: ChartsFixture.steady)
        await history.setDayList(days.map {
            DaySummary(date: $0, distanceMetres: 100, durationSeconds: 60, maxSpeed: 1, pointCount: 10)
        })
        let model = DayModel(day: day, history: history, deletions: ChartsDeletions(script: []))
        model.today = { DaysSummary.today(now, calendar: phoneCalendar) }
        return (model, history)
    }

    /// The decades from 1970 through the one that ends with `year`, as a saved index has them.
    private func decades(through year: Int) throws -> [(LocalDay, LocalDay)] {
        let last = try #require(LocalDay(year: year, month: 12, day: 31))
        return DayRangeWindows.windows(from: LocalDay("1970-01-01")!, to: last)
    }

    @Test("A history that is not saved is asked for again until the hub answers", arguments: calendars)
    func missingHistoryIsRetried(_ identifier: Calendar.Identifier) async throws {
        let rig = try await make(identifier, days: [previous, day, next])
        await rig.history.setFailDays(true)
        await rig.model.load()
        await rig.model.loadNeighbours()
        #expect(rig.model.previousDay == nil && rig.model.nextDay == nil)
        #expect(rig.model.neighboursMissing)

        await rig.history.setFailDays(false)
        await rig.model.refresh()
        #expect(rig.model.previousDay == previous && rig.model.nextDay == next)
        #expect(!rig.model.neighboursMissing)
    }

    @Test("A saved history with no recorded day stays empty and is not asked for again", arguments: calendars)
    func emptyHistoryStaysEmpty(_ identifier: Calendar.Identifier) async throws {
        let rig = try await make(identifier, days: [])
        await rig.history.setSavedRanges(try decades(through: 2039))
        await rig.history.setFailDays(true)
        await rig.model.load()
        await rig.model.loadNeighbours()
        #expect(rig.model.previousDay == nil && rig.model.nextDay == nil)
        #expect(!rig.model.neighboursMissing)

        let asked = await rig.history.dayRequests.count
        await rig.model.refresh()
        #expect(await rig.history.dayRequests.count == asked)
    }

    /// At one moment it is 31 December 2029 west of Greenwich and 1 January 2030 in Greenwich. The window of the
    /// 2030s, which is not saved, holds no day yet in the first place and may hold one in the second.
    @Test("A decade that has not begun needs no saved copy; from its first day it does", arguments: calendars)
    func yearBoundary(_ identifier: Calendar.Identifier) async throws {
        let west = try await make(identifier, hoursFromGMT: -1, days: [previous, day, next])
        await west.history.setSavedRanges(try decades(through: 2029))
        await west.history.setFailDays(true)
        await west.model.loadNeighbours()
        #expect(west.model.previousDay == previous && west.model.nextDay == next)
        #expect(!west.model.neighboursMissing)

        let greenwich = try await make(identifier, days: [previous, day, next])
        await greenwich.history.setSavedRanges(try decades(through: 2029))
        await greenwich.history.setFailDays(true)
        await greenwich.model.loadNeighbours()
        #expect(greenwich.model.previousDay == nil && greenwich.model.nextDay == nil)
        #expect(greenwich.model.neighboursMissing)
    }
}
