import Foundation

/// A strict ISO 8601 date-time reader for GPX `<time>` text. CoreGPX reads only the first six numbers
/// and calls the result UTC, so a UTC offset and fractional seconds are lost.
enum GPXTime {
    /// The largest UTC offset the XML Schema `dateTime` type allows, in seconds.
    private static let maximumOffset = 14 * 3600

    /// `YYYY-MM-DDThh:mm:ss`, then optional `.fraction`, then optional `Z`, `+hh:mm`, `+hhmm` or `+hh`.
    /// No designator means UTC. `24:00:00` (zero minutes, seconds and fraction) is the start of the next
    /// day. The result is on the millisecond the store keeps, rounded half up from the decimal digits.
    /// Anything else, or a value out of range, is nil.
    static func parse(_ text: String) -> Date? { parseChecked(text)?.date }

    /// `parse`, and whether the instant itself (before rounding to the millisecond) is in 1990 to 2100, as
    /// `ImportSanity.plausible` says: 1989-12-31T23:59:59.9995Z is out although it rounds to 1990.
    static func parseChecked(_ text: String) -> (date: Date, inRange: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = Substring(trimmed)
        guard trimmed.utf8.allSatisfy({ $0 < 128 }),
            let year = number(&s, digits: 4), take(&s, "-"), let month = number(&s, digits: 2), take(&s, "-"),
            let day = number(&s, digits: 2), take(&s, "T"), let hour = number(&s, digits: 2), take(&s, ":"),
            let minute = number(&s, digits: 2), take(&s, ":"), let second = number(&s, digits: 2),
            (1...12).contains(month), (1...daysIn(month, year)).contains(day),
            hour <= 24, minute < 60, second < 60
        else { return nil }
        var fraction = Substring()
        if take(&s, ".") {
            fraction = s.prefix { $0.isASCII && $0.isNumber }
            guard !fraction.isEmpty else { return nil }
            s = s.dropFirst(fraction.count)
        }
        guard hour < 24 || (minute == 0 && second == 0 && fraction.allSatisfy { $0 == "0" }) else { return nil }
        guard let offset = zoneOffset(&s) else { return nil }
        guard s.isEmpty else { return nil }
        let seconds = days(fromCivil: year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset
        let date = Date(timeIntervalSince1970: Double(seconds * 1000 + milliseconds(of: fraction)) / 1000)
        // The limits are whole seconds, so the fraction never changes the side the instant is on.
        let whole = Double(seconds)
        return (date, whole >= ImportSanity.earliest.timeIntervalSince1970 && whole < ImportSanity.latest.timeIntervalSince1970)
    }

    /// `Z`, `+hh[:mm]` or `-hh[:mm]` as seconds east of UTC, consumed from `s`; none at all is UTC.
    private static func zoneOffset(_ s: inout Substring) -> Int? {
        guard !s.isEmpty, !take(&s, "Z") else { return 0 }
        let sign: Int
        if take(&s, "+") { sign = 1 } else if take(&s, "-") { sign = -1 } else { return nil }
        guard let h = number(&s, digits: 2), h < 24 else { return nil }
        var m = 0
        if !s.isEmpty {
            _ = take(&s, ":")
            guard let minutes = number(&s, digits: 2), minutes < 60 else { return nil }
            m = minutes
        }
        let offset = sign * (h * 3600 + m * 60)
        return abs(offset) <= maximumOffset ? offset : nil
    }

    /// The fraction digits as whole milliseconds, rounded half up on the fourth digit (integer arithmetic,
    /// so a fraction of any length reads exactly as its decimal text).
    private static func milliseconds(of digits: Substring) -> Int {
        let d = Array(digits.utf8.prefix(4)).map { Int($0) - 48 }
        func at(_ i: Int) -> Int { i < d.count ? d[i] : 0 }
        return at(0) * 100 + at(1) * 10 + at(2) + (at(3) >= 5 ? 1 : 0)
    }

    private static func take(_ s: inout Substring, _ c: Character) -> Bool {
        guard s.first == c else { return false }
        s = s.dropFirst()
        return true
    }

    private static func number(_ s: inout Substring, digits: Int) -> Int? {
        let head = s.prefix(digits)
        guard head.count == digits, head.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(head) else { return nil }
        s = s.dropFirst(digits)
        return n
    }

    private static func daysIn(_ month: Int, _ year: Int) -> Int {
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    /// Days since 1970-01-01 of a proleptic Gregorian date (Hinnant's `days_from_civil`).
    private static func days(fromCivil y: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y - 1 : y
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
