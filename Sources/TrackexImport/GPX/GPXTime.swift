import Foundation

/// A strict ISO 8601 date-time reader for GPX `<time>` text, keeping the UTC offset and fractional seconds.
/// `lenient` reads what `parse` refuses.
enum GPXTime {
    /// The largest UTC offset the XML Schema `dateTime` type allows, in seconds.
    private static let maximumOffset = 14 * 3600

    /// `YYYY-MM-DDThh:mm:ss`, then optional `.fraction` or `,fraction`, then optional `Z`, `+hh:mm`, `+hhmm` or `+hh`.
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
        if take(&s, ".") || take(&s, ",") {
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

extension GPXTime {
    /// The reading for text that `parseChecked` refuses: `year-month-dayThour:minute:second`, taken as UTC. Each
    /// number may have leading whitespace and has at most nine digits; a field past its range rolls over into the
    /// next, as on a calendar. After the seconds and a fraction, which is dropped, only the end or a `Z` may come.
    /// Anything else there can be a UTC offset, and without it the point would land on a wrong hour or day, so the
    /// result is nil. So is the result for any other text, a negative number included.
    static func lenient(_ text: String) -> Date? {
        var rest = Substring(text).utf8
        var fields: [Int] = []
        for separator in ["", "-", "-", "T", ":", ":"] {
            if let expected = separator.utf8.first {
                guard rest.popFirst() == expected else { return nil }
            }
            guard let value = wholeNumber(&rest) else { return nil }
            fields.append(value)
        }
        guard endsAsUTC(rest) else { return nil }
        // Months count from year zero, so month 0 and month 13 land in the neighbouring years.
        let months = fields[0] * 12 + fields[1] - 1
        let year = (months >= 0 ? months : months - 11) / 12
        let day = days(fromCivil: year, months - year * 12 + 1, 1) + fields[2] - 1
        let seconds = day * 86_400 + fields[3] * 3600 + fields[4] * 60 + fields[5]
        return Date(timeIntervalSince1970: Double(seconds))
    }

    /// Whether what follows the seconds leaves the time in UTC: an optional fraction, then the end or a `Z`.
    private static func endsAsUTC(_ rest: Substring.UTF8View) -> Bool {
        var rest = rest
        if let c = rest.first, c == UInt8(ascii: ".") || c == UInt8(ascii: ",") {
            rest = rest.dropFirst().drop { (48...57).contains($0) }
        }
        guard let next = rest.first(where: { $0 != 32 && !(9...13).contains($0) }) else { return true }
        return next == UInt8(ascii: "Z") || next == UInt8(ascii: "z")
    }

    /// Leading whitespace, an optional `+`, then one to nine digits, consumed from `rest`.
    private static func wholeNumber(_ rest: inout Substring.UTF8View) -> Int? {
        while let c = rest.first, c == 32 || (9...13).contains(c) { rest.removeFirst() }
        if rest.first == UInt8(ascii: "+") { rest.removeFirst() }
        var value = 0
        var count = 0
        while let c = rest.first, (48...57).contains(c) {
            count += 1
            guard count <= 9 else { return nil }
            value = value * 10 + Int(c - 48)
            rest.removeFirst()
        }
        return count > 0 ? value : nil
    }
}
