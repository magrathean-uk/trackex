import Foundation
import Testing
@testable import TrackexCore

/// `GET /v1/tiles/summary` (B3b): the small reply tile mode reads instead of the whole-history tracks.
@Suite struct RouteTileSummaryTests {
    @Test func aHubSummaryDecodesWithUnknownFieldsIgnored() throws {
        // Bits 0 and 3 of the first byte, bit 1 of the second: 2016-02-27, 2016-03-01 (leap year) and 2016-03-07.
        let body = Data("""
            {"revision":"0123456789abcdef0123456789abcdef","deletions":7,\
            "days":{"first":"2016-02-27","span":10,"bits":"CQI="},"day_count":3,"vertices":1234567,\
            "points":20000000,"cold":2,"bounds":{"west":18.9,"south":47.4,"east":19.2,"north":47.6},"later":true}
            """.utf8)
        let summary = try RouteTileSummary.decode(body)
        #expect(summary.revision == "0123456789abcdef0123456789abcdef")
        #expect(summary.days == ["2016-02-27", "2016-03-01", "2016-03-07"].map { LocalDay($0)! })
        #expect(summary.deletions == 7)
        #expect(summary.vertices == 1_234_567)
        #expect(summary.points == 20_000_000)
        #expect(summary.cold == 2)
        #expect(summary.bounds == .init(west: 18.9, south: 47.4, east: 19.2, north: 47.6))
    }

    @Test func anEmptyHubHasNoDaysAndNoBounds() throws {
        let summary = try RouteTileSummary.decode(Data(#"""
            {"revision":"r","deletions":0,"days":null,"day_count":0,"vertices":0,"points":0,"cold":0,"bounds":null}
            """#.utf8))
        #expect(summary.days.isEmpty)
        #expect(summary.bounds == nil)
    }

    @Test func civilDayNumbersRoundTripOverTheWholeCalendar() {
        for text in ["0001-01-01", "1600-02-29", "1970-01-01", "2000-02-29", "2026-11-25", "9999-12-31"] {
            let day = LocalDay(text)!
            #expect(LocalDay(civilDayNumber: day.civilDayNumber) == day, "\(text)")
        }
        #expect(LocalDay("1970-01-01")!.civilDayNumber == 0)
        #expect(LocalDay("9999-12-31")!.civilDayNumber - LocalDay("0001-01-01")!.civilDayNumber + 1 == RouteTileSummary.maxSpan)
        #expect(LocalDay(civilDayNumber: LocalDay("9999-12-31")!.civilDayNumber + 1) == nil)
    }

    /// Every supported date, counted on from the first one by the month lengths alone, so neither direction is only
    /// checked against the other. The tile summary and a point must also agree on it.
    @Test func everySupportedDateConvertsBothWaysAndMatchesThePointsDay() throws {
        var number = LocalDay("0001-01-01")!.civilDayNumber
        #expect(number == -719_162)
        #expect(LocalDay(civilDayNumber: number - 1) == nil)
        var wrong: [String] = []
        for year in 1...9999 {
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            for (index, length) in [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].enumerated() {
                for day in 1...length {
                    let date = LocalDay(civilDayNumber: number)
                    if date?.year != year || date?.month != index + 1 || date?.day != day || date?.civilDayNumber != number {
                        wrong.append("\(year)-\(index + 1)-\(day)")
                    }
                    number += 1
                }
            }
        }
        #expect(wrong.isEmpty, "\(wrong.count) wrong, first \(wrong.first ?? "")")
        #expect(LocalDay(civilDayNumber: number) == nil)
        for text in ["1900-02-28", "1900-03-01", "1969-12-31", "1970-01-01", "2000-02-29", "2100-02-28", "2100-03-01"] {
            let day = try #require(LocalDay(text))
            let midnight = Int64(day.civilDayNumber) * 86_400_000
            for offset in [-840, 0, 840] {
                // Local midnight, and the last millisecond before the next one, at the point's own offset.
                for instant in [midnight, midnight + 86_399_999] {
                    let point = Point(
                        timestamp: Date(epochMilliseconds: instant - Int64(offset) * 60_000), utcOffsetMinutes: offset,
                        latitude: 50, longitude: 10, altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: .phone)
                    #expect(point.day == day, "\(text) at \(offset)")
                }
            }
        }
    }

    @Test func fourHundredThousandDaysDecodeFromASmallReply() throws {
        // Blocker 6 (review of d436696): 400,000 drawable days were 5.2 MB of date strings, past the phone's cap.
        let span = 400_000
        let bits = Data(repeating: 0xFF, count: span / 8).base64EncodedString()
        let body = Data(#"""
            {"revision":"r","deletions":0,"days":{"first":"1000-01-01","span":\#(span),"bits":"\#(bits)"},\#
            "day_count":\#(span),"vertices":0,"points":0,"cold":0,"bounds":null}
            """#.utf8)
        #expect(body.count < 100_000)
        let summary = try RouteTileSummary.decode(body)
        #expect(summary.days.count == span)
        #expect(summary.days.first == LocalDay("1000-01-01"))
        #expect(summary.days.last == LocalDay(civilDayNumber: LocalDay("1000-01-01")!.civilDayNumber + span - 1))
    }

    /// The widest summary a hub sends: a day at each end of the dates it accepts (0001-01-01 to 9999-12-31).
    @Test func theWidestSummaryDecodesToBothItsEnds() throws {
        let span = 3_652_059
        var bitmap = Data(repeating: 0, count: (span + 7) / 8)
        bitmap[0] = 1
        bitmap[(span - 1) / 8] |= 1 << ((span - 1) % 8)
        func body(first: String) -> Data {
            Data(#"""
                {"revision":"r","deletions":0,"days":{"first":"\#(first)","span":\#(span),"bits":"\#(bitmap.base64EncodedString())"},\#
                "day_count":2,"vertices":0,"points":0,"cold":0,"bounds":null}
                """#.utf8)
        }
        let widest = body(first: "0001-01-01")
        #expect(widest.count < 1 << 20, "the hub sends at most 1 MiB")
        #expect(try RouteTileSummary.decode(widest).days == [LocalDay("0001-01-01")!, LocalDay("9999-12-31")!])
        // The phone has no year 0, which is why a hub must neither accept nor list one.
        #expect(LocalDay("0000-12-31") == nil)
        #expect(throws: RouteTileSummaryError.malformed) { try RouteTileSummary.decode(body(first: "0000-12-31")) }
    }

    @Test func aDayCountThatDisagreesWithALargeBitmapIsRefused() {
        let span = 400_000
        let bits = Data(repeating: 0xFF, count: span / 8).base64EncodedString()
        for count in [1, span - 1, span + 1] {
            let body = Data(#"""
                {"revision":"r","deletions":0,"days":{"first":"1000-01-01","span":\#(span),"bits":"\#(bits)"},\#
                "day_count":\#(count),"vertices":0,"points":0,"cold":0,"bounds":null}
                """#.utf8)
            #expect(throws: RouteTileSummaryError.malformed, "count \(count)") { try RouteTileSummary.decode(body) }
        }
    }

    @Test func aMalformedSummaryIsRefused() {
        let tail = #""vertices":0,"points":0,"cold":0,"bounds":null}"#
        for body in [
            #"{"deletions":0,"days":null,"day_count":0,"# + tail,
            #"{"revision":"r","days":null,"day_count":0,"# + tail,
            #"{"revision":"r","deletions":0,"days":["2026-01-01"],"day_count":1,"# + tail,
            #"{"revision":"r","deletions":0,"days":{"first":"2026-13-01","span":1,"bits":"AQ=="},"day_count":1,"# + tail,
            #"{"revision":"r","deletions":0,"days":{"first":"2026-01-01","span":9,"bits":"AQ=="},"day_count":1,"# + tail,
            #"{"revision":"r","deletions":0,"days":{"first":"2026-01-01","span":1,"bits":"AQ=="},"day_count":2,"# + tail,
            #"{"revision":"r","deletions":0,"days":{"first":"2026-01-01","span":0,"bits":""},"day_count":0,"# + tail,
            #"{"revision":"r","deletions":0,"days":{"first":"9999-12-31","span":2,"bits":"Ag=="},"day_count":1,"# + tail,
            #"{"revision":"r","deletions":0,"days":null,"day_count":0,"vertices":-1,"points":0,"cold":0,"bounds":null}"#,
            #"{"revision":"r","deletions":0,"days":null,"day_count":0,"vertices":0,"points":0,"cold":0,"#
                + #""bounds":{"west":10,"south":0,"east":5,"north":1}}"#,
            #"{"revision":"r","deletions":0,"days":null,"day_count":0,"vertices":0,"points":0,"cold":0,"#
                + #""bounds":{"west":0,"south":-91,"east":5,"north":1}}"#,
            "not json"
        ] {
            #expect(throws: (any Error).self, "\(body)") { try RouteTileSummary.decode(Data(body.utf8)) }
        }
    }

    @Test func theSegmentBudgetMatchesTheHubsLowerCap() {
        // Review input (B3b): a saturated 65,536-segment city tile drew in about 300 ms on the Mac; the hub's
        // `MAX_SEGMENTS_PER_TILE` came down to a quarter so a dense tile draws in about 100 ms.
        #expect(RouteTilePayload.segmentBudget == 16_384)
    }
}
