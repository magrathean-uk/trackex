import Foundation
import Testing
@testable import TrackexCore

private func point(_ ms: Int64, offset: Int, lat: Double = 50, lon: Double = 10, accuracy: Double = 5) -> Point {
    Point(timestamp: Date(epochMilliseconds: ms), utcOffsetMinutes: offset, latitude: lat, longitude: lon, altitude: nil,
          horizontalAccuracy: accuracy, speed: 1, course: 0, source: .phone)
}

@Suite struct PointDayTests {
    // 2026-06-14T23:30:00Z = 1_781_479_800 s
    private let base: Int64 = 1_781_479_800_000

    @Test func offsetPushesPastMidnight() {
        #expect(point(base, offset: 0).day.description == "2026-06-14")
        #expect(point(base, offset: 29).day.description == "2026-06-14")
        #expect(point(base, offset: 30).day.description == "2026-06-15")
        #expect(point(base, offset: 60).day.description == "2026-06-15")
    }

    @Test func negativeOffsetPullsBeforeMidnight() {
        let justAfter = base + 3_600_000 // 00:30Z on the 15th
        #expect(point(justAfter, offset: 0).day.description == "2026-06-15")
        #expect(point(justAfter, offset: -30).day.description == "2026-06-15")
        #expect(point(justAfter, offset: -31).day.description == "2026-06-14")
        #expect(point(justAfter, offset: -840).day.description == "2026-06-14")
    }

    @Test func dayIsIndependentOfHostTimeZoneAndHandlesEpochAndLeapDay() {
        #expect(point(0, offset: 0).day.description == "1970-01-01")
        #expect(point(-1, offset: 0).day.description == "1969-12-31")
        #expect(point(-1, offset: 60).day.description == "1970-01-01")
        #expect(point(1_709_164_800_000, offset: 0).day.description == "2024-02-29")
        #expect(point(1_709_164_799_999, offset: 0).day.description == "2024-02-28")
        #expect(point(1_709_164_799_999, offset: 1).day.description == "2024-02-29")
    }

    @Test func distanceIsHaversine() {
        let d = point(0, offset: 0, lat: 0, lon: 0).distance(to: point(0, offset: 0, lat: 0, lon: 1))
        #expect(abs(d - 111_195.08) < 0.5)
        #expect(point(0, offset: 0).distance(to: point(0, offset: 0)) == 0)
    }

    @Test func civilFormatRoundTripsNegativeEpoch() {
        let text = CivilTime.format(epochMilliseconds: -1, offsetMinutes: 0)
        #expect(text == "1969-12-31T23:59:59.999Z")
        #expect(CivilTime.parse(text)?.epochMilliseconds == -1)
    }
}

/// Review of round 1: Int is 32 bits on the watch (arm64_32), so epoch milliseconds (about 1.8 trillion on
/// 23 Nov 2026) must be Int64 in every step from the fix to the encoded point.
@Suite struct EpochMillisecondsWidthTests {
    private let watchDay: Int64 = 1_795_420_800_123

    @Test func epochMillisecondsAreSixtyFourBit() {
        let date = Date(epochMilliseconds: watchDay)
        let ms: Int64 = date.epochMilliseconds
        #expect(ms == watchDay)
        #expect(type(of: date.epochMilliseconds) == Int64.self)
        #expect(ms > Int64(Int32.max))
    }

    @Test func formatParseAndDayAgreeBeyondThirtyTwoBits() throws {
        let text = CivilTime.format(epochMilliseconds: watchDay, offsetMinutes: 0)
        #expect(text == "2026-11-23T08:00:00.123Z")
        #expect(CivilTime.parse(text)?.epochMilliseconds == watchDay)
        let p = point(watchDay, offset: 60)
        #expect(p.day == LocalDay(year: 2026, month: 11, day: 23))
        let decoded = try JSONDecoder().decode(Point.self, from: JSONEncoder().encode(p))
        #expect(decoded.timestamp.epochMilliseconds == watchDay)
    }
}
