import Foundation
import Testing
@testable import TrackexCore

/// 2028-02-28T10:00:00Z: midnight at the start of the leap day at UTC+14.
private let leapMidnight: Int64 = 1_835_344_800_000

private func at(_ milliseconds: Int64) -> Date { Date(epochMilliseconds: milliseconds) }

private func area(longitude: Double = 10, deletedAt: Int64, confirmedAt: Int64? = nil) -> PurgedArea {
    PurgedArea(circle: ZoneCircle(centre: Coordinate(latitude: 50, longitude: longitude), radiusMetres: 100),
               deletedAt: at(deletedAt), confirmedAt: confirmedAt.map { at($0) })
}

/// A synthetic day with one line west to east through both test circles.
private func track(_ date: LocalDay) -> DayTrack {
    let line = TrackLine(
        coordinates: [Coordinate(latitude: 50, longitude: 9.99), Coordinate(latitude: 50, longitude: 10.02)],
        source: .phone, meanSpeed: 1, visits: 0)
    return DayTrack(date: date, lines: [line])
}

/// The rule without any cache: the circles of each day asked of each area afresh.
private func control(
    _ days: [DayTrack], fetchedAt: Date, dayFetchedAt: [LocalDay: Date], areas: [PurgedArea]
) -> [DayTrack] {
    days.compactMap { day in
        let read = dayFetchedAt[day.date] ?? fetchedAt
        let circles = areas.filter { $0.applies(toValueFetchedAt: read) && $0.mayHoldEarlierPoints(day.date) }.map(\.circle)
        guard !circles.isEmpty else { return day }
        var clipped = day
        clipped.lines = day.lines.flatMap { $0.clipped(outside: circles) }
        return clipped.lines.isEmpty ? nil : clipped
    }
}

@Suite struct PurgedAreaTests {
    private let days = [LocalDay("2028-03-01")!, LocalDay("2028-02-28")!, LocalDay("2028-02-29")!].map(track)

    @Test(arguments: [(leapMidnight, "2028-02-29"), (leapMidnight - 1, "2028-02-28")])
    func theCutOffIsTheLocalDayAtUTCPlus14(deletedAt: Int64, last: String) {
        let areas = [area(deletedAt: deletedAt)]
        #expect(PurgedArea.latestDay(of: at(deletedAt)) == LocalDay(last))
        let result = PurgedArea.clip(days, fetchedAt: at(deletedAt), areas: areas)
        #expect(result.map(\.date) == days.map(\.date), "the order of the days is kept")
        #expect(result.map(\.lines.count) == days.map { $0.date <= LocalDay(last)! ? 2 : 1 })
        #expect(result == control(days, fetchedAt: at(deletedAt), dayFetchedAt: [:], areas: areas))
    }

    /// Confirmation is per day: a day read after it is left alone, whatever the other days of the value were.
    @Test func eachDayKeepsItsOwnReadTimeAndAreaOrder() {
        let areas = [
            area(longitude: 10.01, deletedAt: leapMidnight),
            area(deletedAt: leapMidnight, confirmedAt: leapMidnight + 1000),
            area(deletedAt: leapMidnight - 1)
        ]
        let fetchedAt = at(leapMidnight + 500)
        let later = [LocalDay("2028-02-28")!: at(leapMidnight + 2000)]
        let result = PurgedArea.clip(days, fetchedAt: fetchedAt, dayFetchedAt: later, areas: areas)
        #expect(result == control(days, fetchedAt: fetchedAt, dayFetchedAt: later, areas: areas))
        #expect(result[1].lines.allSatisfy { $0.cutAt == [areas[0].circle, areas[2].circle] })
        #expect(result[2].lines.allSatisfy { $0.cutAt == [areas[0].circle, areas[1].circle] })
    }

    @Test func eachApplicableCutOffIsConvertedOncePerCall() {
        let many = (2018...2027).flatMap { year in
            (1...12).flatMap { month in (1...28).map { track(LocalDay(year: year, month: month, day: $0)!) } }
        }
        let fetchedAt = at(leapMidnight)
        // Ten areas that apply, and one the hub confirmed before the value was read.
        let areas = (0..<10).map { area(deletedAt: leapMidnight - Int64($0) * 86_400_000) }
            + [area(deletedAt: leapMidnight, confirmedAt: leapMidnight - 1)]
        var conversions: [Date] = []
        func clip(_ days: [DayTrack]) -> [DayTrack] {
            conversions = []
            return PurgedArea.clip(days, fetchedAt: fetchedAt, dayFetchedAt: [:], areas: areas) {
                conversions.append($0)
                return PurgedArea.latestDay(of: $0)
            }
        }
        #expect(clip(many) == control(many, fetchedAt: fetchedAt, dayFetchedAt: [:], areas: areas))
        #expect(conversions == areas.prefix(10).map(\.deletedAt))
        #expect(clip([]).isEmpty)
        #expect(conversions.isEmpty)
        // Nothing carries over to the next call.
        _ = clip(Array(many.prefix(2)))
        #expect(conversions.count == 10)
    }
}
