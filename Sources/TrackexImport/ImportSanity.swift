import Foundation

/// The limits every imported position passes before it reaches the store. A value outside them is
/// replaced by "unknown" (course, speed, accuracy, altitude) or the whole point is skipped (position,
/// time, a known accuracy that is too poor), and the importer counts what it skipped.
enum ImportSanity {
    /// 1990-01-01 00:00:00 UTC.
    static let earliest = Date(timeIntervalSince1970: 631_152_000)
    /// 2101-01-01 00:00:00 UTC: years 1990 to 2100 are accepted.
    static let latest = Date(timeIntervalSince1970: 4_133_980_800)
    /// Imported fixes with a known accuracy worse than this are skipped (unknown accuracy is kept).
    static let maximumAccuracyMetres = 100.0
    /// Altitude bound in metres either way; anything beyond is treated as unknown.
    static let altitudeLimit = 100_000.0

    /// False for non-finite dates and for years outside 1990 to 2100.
    static func plausible(_ date: Date) -> Bool {
        date >= earliest && date < latest
    }

    static func validCoordinate(_ latitude: Double, _ longitude: Double) -> Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    /// Degrees in 0..<360, else -1 (unknown).
    static func course(_ value: Double?) -> Double {
        guard let value, (0..<360).contains(value) else { return -1 }
        return value
    }

    /// A finite value of at least zero, else -1 (unknown).
    static func nonNegative(_ value: Double?) -> Double {
        guard let value, value.isFinite, value >= 0 else { return -1 }
        return value
    }

    static func altitude(_ value: Double?) -> Double? {
        guard let value, value.isFinite, abs(value) <= altitudeLimit else { return nil }
        return value
    }

    /// The accuracy to store: -1 when unknown, the value when 0...100 m, nil when the fix is too poor to keep.
    static func accuracy(_ value: Double) -> Double? {
        guard !value.isNaN else { return -1 }
        if value < 0 { return -1 }
        return value <= maximumAccuracyMetres ? value : nil
    }

    /// The device's own UTC offset in minutes at `date`, for files that carry no zone.
    static func deviceOffsetMinutes(_ date: Date) -> Int {
        TimeZone.current.secondsFromGMT(for: date) / 60
    }
}
