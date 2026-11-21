import Foundation

/// A strict ISO 8601 date-time reader for GPX `<time>` text. CoreGPX reads only the first six numbers
/// and calls the result UTC, so a UTC offset and fractional seconds are lost.
enum GPXTime {
    /// `YYYY-MM-DDThh:mm:ss`, then optional `.fraction`, then optional `Z`, `+hh:mm`, `+hhmm` or `+hh`.
    /// No designator means UTC. Anything else, or a value out of range, is nil.
    static func parse(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = Substring(trimmed)
        guard trimmed.utf8.allSatisfy({ $0 < 128 }),
            let year = number(&s, digits: 4), take(&s, "-"), let month = number(&s, digits: 2), take(&s, "-"),
            let day = number(&s, digits: 2), take(&s, "T"), let hour = number(&s, digits: 2), take(&s, ":"),
            let minute = number(&s, digits: 2), take(&s, ":"), let second = number(&s, digits: 2),
            (1...12).contains(month), (1...daysIn(month, year)).contains(day),
            hour < 24, minute < 60, second < 60
        else { return nil }
        var fraction = 0.0
        if take(&s, ".") {
            let digits = s.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, let f = Double("0." + digits) else { return nil }
            fraction = f
            s = s.dropFirst(digits.count)
        }
        var offset = 0
        if !s.isEmpty, !take(&s, "Z") {
            let sign: Int
            if take(&s, "+") { sign = 1 } else if take(&s, "-") { sign = -1 } else { return nil }
            guard let h = number(&s, digits: 2), h < 24 else { return nil }
            var m = 0
            if !s.isEmpty {
                _ = take(&s, ":")
                guard let minutes = number(&s, digits: 2), minutes < 60 else { return nil }
                m = minutes
            }
            offset = sign * (h * 3600 + m * 60)
        }
        guard s.isEmpty else { return nil }
        let seconds = days(fromCivil: year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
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
