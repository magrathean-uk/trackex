import Foundation
import Testing
import TrackexCore

/// The strict UTC wire form (#75), read without a regular expression or a calendar.
@Suite struct UTCTimestampTextTests {
    /// How the hub client read it before: the reference for what is accepted and which instant it is.
    private func reference(_ text: String) throws -> Date? {
        let regex = try NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,3}))?Z$"#)
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let fields = (1...7).map { index in Range(match.range(at: index), in: text).flatMap { Int(text[$0]) } }
        guard let year = fields[0], let month = fields[1], let day = fields[2], let hour = fields[3], let minute = fields[4],
              let second = fields[5], let date = LocalDay(year: year, month: month, day: day), hour < 24, minute < 60, second < 60
        else { return nil }
        let digits = Range(match.range(at: 7), in: text).map { text[$0].count } ?? 3
        let millis = (fields[6] ?? 0) * [1: 100, 2: 10][digits, default: 1]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let whole = calendar.date(from: DateComponents(
            year: date.year, month: date.month, day: date.day, hour: hour, minute: minute, second: second))
        return whole.map { Date(epochMilliseconds: $0.epochMilliseconds + Int64(millis)) }
    }

    @Test func validTextsAreTheSameInstantAsBefore() throws {
        for text in [
            "2026-06-14T07:00:00Z", "2026-06-14T07:00:00.2Z", "2026-06-14T07:00:00.25Z", "2026-06-14T07:00:00.250Z",
            "2026-06-14T07:00:00.007Z", "2024-02-29T23:59:59.999Z", "2000-02-29T00:00:00Z", "1970-01-01T00:00:00Z",
            "1969-12-31T23:59:59.999Z", "1904-02-29T12:00:00.5Z", "1600-02-29T00:00:00Z", "9999-12-31T23:59:59.999Z",
            // Hours the clocks skip or repeat somewhere: UTC has all of them.
            "2026-03-29T01:30:00Z", "2026-03-29T02:30:00Z", "2026-10-25T01:30:00Z"
        ] {
            let date = try #require(Date(utcTimestampText: text), "\(text)")
            #expect(try reference(text) == date, "\(text)")
        }
        #expect(Date(utcTimestampText: "0001-01-01T00:00:00Z")?.epochMilliseconds == -62_135_596_800_000)
    }

    @Test func invalidTextsAreStillRefused() throws {
        for text in [
            "", "Z", "2026-06-14", "2026-06-14T07:00Z", "2026-06-14 07:00:00Z", "2026-06-14T07:00:00", "2026-06-14T07:00:00z",
            "2026-06-14T08:00:00+01:00", "2026-06-14T07:00:00+00:00", "2026-06-14T07:00:00-0000", "2026-06-14T07:00:00.Z",
            "2026-06-14T07:00:00.2500Z", "2026-06-14T07:00:00.0000Z", "2026-06-14T07:00:00,5Z", "2026-6-14T07:00:00Z",
            "2026-02-29T07:00:00Z", "1900-02-29T07:00:00Z", "2026-02-30T07:00:00Z", "2026-04-31T07:00:00Z",
            "2026-13-01T07:00:00Z", "2026-00-10T07:00:00Z", "2026-06-00T07:00:00Z", "0000-06-14T07:00:00Z",
            "2026-06-14T24:00:00Z", "2026-06-14T07:60:00Z", "2026-06-14T07:00:60Z", " 2026-06-14T07:00:00Z",
            "2026-06-14T07:00:00Z ", "12026-06-14T07:00:00Z", "-026-06-14T07:00:00Z"
        ] {
            #expect(Date(utcTimestampText: text) == nil, "\(text)")
            #expect(try reference(text) == nil, "\(text)")
        }
        // The expression let these two through: a line break at the end, and digits of another script.
        #expect(Date(utcTimestampText: "2026-06-14T07:00:00Z\n") == nil)
        #expect(Date(utcTimestampText: "2026-06-14T07:00:00.٢Z") == nil)
    }

    /// Year 0000 is for the hub's deletion of points an older hub stored: the phone reads no such time, and writes its
    /// first year with four digits.
    @Test func yearZeroIsRefusedAndTheFirstYearKeepsFourDigits() {
        #expect(Date(utcTimestampText: "0000-02-29T12:00:00Z") == nil)
        #expect(Date(utcTimestampText: "0000-12-31T23:59:59.999Z") == nil)
        #expect(Date(epochMilliseconds: -62_135_596_800_000).utcTimestampText == "0001-01-01T00:00:00Z")
    }

    /// Every date the reader takes is one a point can have. Foundation's calendar has no 5 to 14 October 1582, and none
    /// for the day a device's own zone skipped, as Samoa did 30 December 2011; it has leap days in 1500 that the hub
    /// does not.
    @Test func everyDateReadIsADayAPointCanHave() throws {
        for day in ["1582-10-04", "1582-10-05", "1582-10-10", "1582-10-14", "1582-10-15", "2011-12-29", "2011-12-30",
                    "2011-12-31", "0004-02-29", "1600-02-29", "9999-12-31"] {
            let date = try #require(Date(utcTimestampText: "\(day)T12:00:00Z"), "\(day)")
            let point = Point(
                timestamp: date, utcOffsetMinutes: 0, latitude: 10, longitude: -30, altitude: nil, horizontalAccuracy: 5,
                speed: 5, course: 0, source: .overland)
            #expect(point.day.description == day)
            #expect(LocalDay(day) == point.day)
        }
        for day in ["0100-02-29", "1500-02-29", "1700-02-29", "1582-10-32", "2011-12-32"] {
            #expect(Date(utcTimestampText: "\(day)T12:00:00Z") == nil && LocalDay(day) == nil, "\(day)")
        }
        for days in stride(from: -719_162, through: 2_932_896, by: 97) {
            let date = Date(epochMilliseconds: Int64(days) * 86_400_000)
            let text = date.utcTimestampText
            #expect(Date(utcTimestampText: text) == date && LocalDay(String(text.prefix(10))) != nil, "\(text)")
        }
    }

    /// Every fourth hour or so from 1890 to 2110, written and read again.
    @Test func whatIsWrittenIsReadBack() throws {
        for step in 0..<20_000 {
            let date = Date(epochMilliseconds: -2_524_521_600_000 + Int64(step) * 347_155_777)
            #expect(Date(utcTimestampText: date.utcTimestampText) == date)
        }
    }
}
