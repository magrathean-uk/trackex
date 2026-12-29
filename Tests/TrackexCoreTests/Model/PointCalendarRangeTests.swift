import Foundation
import Testing
import TrackexCore

/// The first and last days a point can have (#74): the UTC instant and the local date must both lie in years 1 to
/// 9999. Synthetic positions in open ocean.
@Suite struct PointCalendarRangeTests {
    private static let minute: Int64 = 60_000
    /// 0001-01-01T00:00:00Z and 9999-12-31T23:59:59.999Z.
    private static let first: Int64 = -62_135_596_800_000
    private static let last: Int64 = 253_402_300_799_999

    private static func point(_ milliseconds: Int64, offset: Int, metresNorth: Double = 0) -> Point {
        Point(
            timestamp: Date(epochMilliseconds: milliseconds), utcOffsetMinutes: offset,
            latitude: 10 + metresNorth / Contract.earthRadiusMetres * 180 / .pi, longitude: -30, altitude: nil,
            horizontalAccuracy: 5, speed: 5, course: 0, source: .phone)
    }

    private struct Case {
        let milliseconds: Int64
        let offset: Int
        let day: String?

        init(_ milliseconds: Int64, _ offset: Int, _ day: String?) {
            self.milliseconds = milliseconds
            self.offset = offset
            self.day = day
        }
    }

    @Test func aPointHasADayOnlyInsideTheCalendar() {
        let first = Self.first, last = Self.last, hour = 60 * Self.minute
        let cases = [
            Case(first, 0, "0001-01-01"), Case(first, 60, "0001-01-01"), Case(first, 840, "0001-01-01"),
            Case(first, -1, nil), Case(first, -60, nil), Case(first - 1, 0, nil), Case(first - 1, 60, nil),
            Case(first + hour, -60, "0001-01-01"), Case(first + hour - 1, -60, nil),
            Case(first + 24 * hour, 0, "0001-01-02"),
            Case(last, 0, "9999-12-31"), Case(last, -60, "9999-12-31"), Case(last, -840, "9999-12-31"),
            Case(last, 1, nil), Case(last, 60, nil), Case(last + 1, 0, nil), Case(last + 1, -60, nil),
            Case(last - hour, 60, "9999-12-31"), Case(last - hour + 1, 60, nil),
            Case(last - 24 * hour, 0, "9999-12-30")
        ]
        for one in cases {
            let point = Self.point(one.milliseconds, offset: one.offset)
            #expect(point.calendarDay?.description == one.day, "\(one)")
            #expect(point.hasDay == (one.day != nil), "\(one)")
        }
    }

    @Test func aCachedPointWithoutADayIsRefused() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.userInfo[Point.cacheFormKey] = true
        decoder.userInfo[Point.cacheFormKey] = true
        let edge = Self.point(Self.last - 60 * Self.minute, offset: 60)
        #expect(try decoder.decode(Point.self, from: encoder.encode(edge)) == edge)
        for bad in [Self.point(Self.last, offset: 60), Self.point(Self.first, offset: -60)] {
            let data = try encoder.encode(bad)
            #expect(throws: DecodingError.self) { try decoder.decode(Point.self, from: data) }
        }
    }

    private static let zone = ZoneCircle(
        centre: Coordinate(latitude: 10 + 300 / Contract.earthRadiusMetres * 180 / .pi, longitude: -30), radiusMetres: 100)

    private func filtered(_ points: [Point]) -> [Point] {
        var state = ZoneFilterState()
        let filter = ZoneFilter()
        return filter.filter(points, zones: [Self.zone], state: &state) + filter.finish(zones: [Self.zone], state: &state)
    }

    /// 22:59:50Z at +60 and 23:00:50Z at 0 both fall on the last day. The point where the route enters the zone,
    /// 23:00:10Z, would take the first one's offset and fall after it.
    @Test func aRimPointAfterTheLastDayIsLeftOut() {
        let from = Self.point(Self.last - 60 * Self.minute - 9_999, offset: 60)
        let to = Self.point(Self.last - 60 * Self.minute + 50_001, offset: 0, metresNorth: 600)
        let out = filtered([from, to])
        #expect(out.map(\.synthetic) == [false, true, false])
        #expect(out.allSatisfy { $0.calendarDay == LocalDay("9999-12-31") })
        #expect(out.map(\.breakBefore) == [false, true, false], "the route still breaks at the zone")
    }

    /// At the first day it is the point where the route leaves the zone, which carries the break.
    @Test func theBreakOfARimPointBeforeTheFirstDayPassesOn() {
        let from = Self.point(Self.first + 60 * Self.minute - 50_000, offset: 0)
        let to = Self.point(Self.first + 60 * Self.minute + 10_000, offset: -60, metresNorth: 600)
        let out = filtered([from, to])
        #expect(out.map(\.synthetic) == [false, true, false])
        #expect(out.allSatisfy { $0.calendarDay == LocalDay("0001-01-01") })
        #expect(out.map(\.breakBefore) == [false, false, true])
    }
}
