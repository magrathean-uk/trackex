import Foundation
import TrackexCore

/// Turns one decoded Timeline element into points. Both functions are pure.
enum TimelineParsing {
    /// A legacy Takeout `Records.json` entry; nil when it is not a usable position: no coordinate, a
    /// time outside 1990 to 2100, or a known accuracy worse than 100 m. A `timestamp` ending in `Z`
    /// and `timestampMs` carry no zone of their own, so `localOffset` supplies the offset that files
    /// the point under the owner's local day; an explicit offset in the text is kept.
    static func recordPoint(
        _ object: [String: Any], localOffset: (Date) -> Int = ImportSanity.deviceOffsetMinutes
    ) -> Point? {
        guard let latE7 = number(object["latitudeE7"]), let lonE7 = number(object["longitudeE7"]) else { return nil }
        let lat = latE7 / 1e7
        let lon = lonE7 / 1e7
        guard validCoordinate(lat, lon) else { return nil }
        let date: Date
        var explicitOffset: Int?
        if let text = object["timestamp"] as? String, let parsed = parseISO8601(text) {
            date = parsed.date
            if !text.hasSuffix("Z") { explicitOffset = parsed.offsetMinutes }
        } else if let ms = number(object["timestampMs"]) ?? (object["timestampMs"] as? String).flatMap({ Double($0) }),
                  ms.isFinite {
            date = Date(timeIntervalSince1970: ms / 1000)
        } else {
            return nil
        }
        guard ImportSanity.plausible(date), let accuracy = ImportSanity.accuracy(number(object["accuracy"]) ?? -1)
        else { return nil }
        return Point(
            timestamp: date, utcOffsetMinutes: explicitOffset ?? localOffset(date), latitude: lat, longitude: lon,
            altitude: ImportSanity.altitude(number(object["altitude"])), horizontalAccuracy: accuracy,
            speed: ImportSanity.nonNegative(number(object["velocity"])),
            course: ImportSanity.course(number(object["heading"])), source: .timeline)
    }

    /// The points of one `semanticSegments` entry's `timelinePath`, the first with `breakBefore`.
    /// `skipped` counts path entries that were unusable; a segment without a path counts as one.
    static func segmentPoints(_ object: [String: Any]) -> (points: [Point], skipped: Int) {
        guard let path = object["timelinePath"] as? [Any], !path.isEmpty else { return ([], 1) }
        let start = (object["startTime"] as? String).flatMap(parseISO8601)
        var points: [Point] = []
        for case let entry as [String: Any] in path {
            guard let text = entry["point"] as? String, let coordinate = parseCoordinate(text) else { continue }
            let time: (date: Date, offsetMinutes: Int)?
            if let timeText = entry["time"] as? String {
                time = parseISO8601(timeText)
            } else if let start, let minutes = number(entry["durationMinutesOffsetFromStartTime"])
                ?? (entry["durationMinutesOffsetFromStartTime"] as? String).flatMap({ Double($0) }), minutes.isFinite {
                time = (start.date.addingTimeInterval(minutes * 60), start.offsetMinutes)
            } else {
                time = nil
            }
            guard let time, ImportSanity.plausible(time.date) else { continue }
            points.append(Point(
                timestamp: time.date, utcOffsetMinutes: time.offsetMinutes, latitude: coordinate.latitude,
                longitude: coordinate.longitude, altitude: nil, horizontalAccuracy: -1, speed: -1, course: -1,
                source: .timeline))
        }
        let skipped = path.count - points.count
        if var first = points.first {
            first.breakBefore = true
            points[0] = first
        }
        return (points, skipped)
    }

    // MARK: Values

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    private static func validCoordinate(_ lat: Double, _ lon: Double) -> Bool {
        (-90...90).contains(lat) && (-180...180).contains(lon)
    }

    /// `48.1°, 11.5°`, `48.1, 11.5` or `geo:48.1,11.5`.
    static func parseCoordinate(_ text: String) -> Coordinate? {
        let cleaned = text.replacingOccurrences(of: "geo:", with: "").replacingOccurrences(of: "°", with: "")
        let parts = cleaned.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]), validCoordinate(lat, lon)
        else { return nil }
        return Coordinate(latitude: lat, longitude: lon)
    }

    /// `YYYY-MM-DDTHH:MM:SS[.fff](Z|+HH:MM|-HH:MM|+HHMM)`; the offset is kept for the point's day.
    static func parseISO8601(_ text: String) -> (date: Date, offsetMinutes: Int)? {
        let b = Array(text.utf8)
        func digits(_ from: Int, _ count: Int) -> Int? {
            guard from + count <= b.count else { return nil }
            var value = 0
            for i in from..<from + count {
                guard b[i] >= 0x30, b[i] <= 0x39 else { return nil }
                value = value * 10 + Int(b[i] - 0x30)
            }
            return value
        }
        guard b.count >= 20, b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54 || b[10] == 0x20, b[13] == 0x3A, b[16] == 0x3A,
              let y = digits(0, 4), let mo = digits(5, 2), let d = digits(8, 2), let h = digits(11, 2),
              let mi = digits(14, 2), let s = digits(17, 2),
              (1...12).contains(mo), (1...31).contains(d), h < 24, mi < 60, s < 61
        else { return nil }
        var i = 19
        var fraction = 0.0
        if i < b.count, b[i] == 0x2E {
            i += 1
            var scale = 0.1
            while i < b.count, b[i] >= 0x30, b[i] <= 0x39 {
                fraction += Double(b[i] - 0x30) * scale
                scale /= 10
                i += 1
            }
        }
        var offset = 0
        if i < b.count, b[i] == 0x5A, i + 1 == b.count {
            offset = 0
        } else if i < b.count, b[i] == 0x2B || b[i] == 0x2D {
            let sign = b[i] == 0x2B ? 1 : -1
            guard let oh = digits(i + 1, 2) else { return nil }
            let mStart = i + 3 < b.count && b[i + 3] == 0x3A ? i + 4 : i + 3
            let om = mStart == b.count ? 0 : digits(mStart, 2)
            guard let om, oh < 24, om < 60, mStart + (mStart == b.count ? 0 : 2) == b.count else { return nil }
            offset = sign * (oh * 60 + om)
        } else {
            return nil
        }
        let days = daysFromCivil(year: y, month: mo, day: d)
        let seconds = Double(days * 86_400 + h * 3600 + mi * 60 + s - offset * 60) + fraction
        return (Date(timeIntervalSince1970: seconds), offset)
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar.
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
