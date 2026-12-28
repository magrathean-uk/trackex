import Foundation

struct CivilDate: Equatable {
    var year: Int
    var month: Int
    var day: Int
}

/// Calendar arithmetic that does not depend on the host time zone (Hinnant's civil-date algorithms).
enum CivilTime {
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civilFromDays(_ days: Int) -> CivilDate {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return CivilDate(year: year, month: month, day: day)
    }

    static func floorDiv<T: BinaryInteger>(_ a: T, _ b: T) -> T {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }

    /// An ISO 8601 date-time with an explicit offset, as a UTC instant in milliseconds plus the offset.
    struct Stamp: Equatable {
        /// 64 bits: Int is 32 bits on the watch (arm64_32), and today's epoch milliseconds do not fit.
        var epochMilliseconds: Int64
        var offsetMinutes: Int
    }

    /// Parses `YYYY-MM-DDTHH:MM:SS[.fff...](Z|+HH:MM|+HHMM)` strictly. Digits after the third
    /// fractional digit are truncated. Nil for a missing offset, an impossible date or time, or an
    /// offset beyond 14 hours.
    static func parse(_ text: String) -> Stamp? {
        var scan = Scanner8(bytes: Array(text.utf8))
        guard let y = scan.digits(4), scan.eat(45), let mo = scan.digits(2), scan.eat(45), let d = scan.digits(2), scan.eat(84),
              let h = scan.digits(2), scan.eat(58), let mi = scan.digits(2), scan.eat(58), let s = scan.digits(2),
              isDate(year: y, month: mo, day: d), h < 24, mi < 60, s < 60,
              let millis = scan.fraction(), let offset = scan.offset(), scan.atEnd
        else { return nil }
        let seconds = Int64(daysFromCivil(year: y, month: mo, day: d)) * 86_400 + Int64(h * 3600 + mi * 60 + s - offset * 60)
        return Stamp(epochMilliseconds: seconds * 1000 + Int64(millis), offsetMinutes: offset)
    }

    /// Whether the numbers form a real Gregorian date in years 1 to 9999, the calendar carried back before 1582 as on
    /// the hub. Foundation's calendar leaves out ten days of that year, and any day a time zone skipped.
    static func isDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else { return false }
        return civilFromDays(daysFromCivil(year: year, month: month, day: day)) == CivilDate(year: year, month: month, day: day)
    }

    /// Byte cursor for `parse`.
    private struct Scanner8 {
        let bytes: [UInt8]
        var i = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var atEnd: Bool { i == bytes.count }

        mutating func digits(_ n: Int) -> Int? {
            guard i + n <= bytes.count else { return nil }
            var v = 0
            for k in 0..<n {
                let c = bytes[i + k]
                guard c >= 48, c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            i += n
            return v
        }

        mutating func eat(_ c: UInt8) -> Bool {
            guard i < bytes.count, bytes[i] == c else { return false }
            i += 1
            return true
        }

        /// Optional `.digits`; milliseconds, with digits beyond the third truncated. Nil when `.` has no digit.
        mutating func fraction() -> Int? {
            guard eat(46) else { return 0 }
            var millis = 0
            var count = 0
            while i < bytes.count, bytes[i] >= 48, bytes[i] <= 57 {
                if count < 3 { millis = millis * 10 + Int(bytes[i] - 48) }
                count += 1
                i += 1
            }
            guard count > 0 else { return nil }
            return count < 3 ? millis * [10, 100][2 - count] : millis
        }

        /// `Z`, `+HH:MM`, `+HHMM`: minutes east of UTC, or nil.
        mutating func offset() -> Int? {
            if eat(90) { return 0 }
            guard i < bytes.count, bytes[i] == 43 || bytes[i] == 45 else { return nil }
            let sign = bytes[i] == 43 ? 1 : -1
            i += 1
            guard let oh = digits(2) else { return nil }
            _ = eat(58)
            guard let om = digits(2), oh < 24, om < 60, oh * 60 + om <= 840 else { return nil }
            return sign * (oh * 60 + om)
        }
    }

    /// Formats the instant at the given offset: `Z` for 0, otherwise `+HH:MM`; milliseconds only when non-zero.
    static func format(epochMilliseconds: Int64, offsetMinutes: Int, utcDesignator: Bool = true) -> String {
        let local = epochMilliseconds + Int64(offsetMinutes) * 60_000
        let totalSeconds = floorDiv(local, 1000)
        let millis = Int(local - totalSeconds * 1000)
        let days = floorDiv(totalSeconds, 86_400)
        let secOfDay = Int(totalSeconds - days * 86_400)
        let c = civilFromDays(Int(days))
        var text = String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d", c.year, c.month, c.day,
            secOfDay / 3600, (secOfDay % 3600) / 60, secOfDay % 60)
        if millis != 0 { text += String(format: ".%03d", millis) }
        if offsetMinutes == 0, utcDesignator {
            text += "Z"
        } else {
            let a = abs(offsetMinutes)
            text += String(format: "%@%02d:%02d", offsetMinutes < 0 ? "-" : "+", a / 60, a % 60)
        }
        return text
    }
}

extension Date {
    /// The instant in whole milliseconds since the Unix epoch (the wire precision). Int64 end to end: Int is
    /// 32 bits on the watch (arm64_32), where today's value (about 1.8 trillion) would trap.
    public var epochMilliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }

    public init(epochMilliseconds: Int64) { self.init(timeIntervalSince1970: Double(epochMilliseconds) / 1000) }

    /// Whether an ISO 8601 date-time the point decoder reads is also in the stricter `defs.utc_timestamp` form: `Z`
    /// and no offset, and at most three digits of a second. It does not check the date.
    public static func isUTCTimestampForm(_ text: String) -> Bool { text.utf8.last == 90 && text.utf8.count <= 24 }

    /// Reads the `defs.utc_timestamp` wire form strictly: `YYYY-MM-DDTHH:MM:SS[.f]Z`, with one to three digits of a
    /// second. Nil for anything else, an offset or an impossible date included.
    public init?(utcTimestampText text: String) {
        guard Self.isUTCTimestampForm(text), let stamp = CivilTime.parse(text) else { return nil }
        self.init(epochMilliseconds: stamp.epochMilliseconds)
    }

    /// The `defs.utc_timestamp` wire form: UTC with `Z`, milliseconds only when not zero.
    public var utcTimestampText: String { CivilTime.format(epochMilliseconds: epochMilliseconds, offsetMinutes: 0) }
}
