import Foundation
import SwiftUI
import TrackexCore

/// Builds the speed-over-time chart of a day for `TTSeriesCanvas`. x is hours since the day's first
/// point, y is the locale's road speed unit (km/h, or mph in a miles locale). Segments and unknown
/// or implausible speeds split the series into runs, never a line across missing data.
public enum SpeedChartModel {
    public static let metresPerSecondToKmh = 3.6

    /// A scrub reads the nearest sample only when it is this close, in hours (the segment gap).
    private static let readoutReachHours = Contract.segmentGapSeconds / 3600

    private struct Sample: Sendable {
        let hours: Double
        let metresPerSecond: Double
    }

    /// Nil when no point has a known speed, so the screen shows an empty state rather than a flat line.
    public static func make(points: [Point], locale: Locale = .autoupdatingCurrent) -> TTSeriesCanvas.Model? {
        let ordered = points.sorted { $0.timestamp < $1.timestamp }
        guard let first = ordered.first else { return nil }
        let start = first.timestamp
        var runs: [[CGPoint]] = []
        var samples: [Sample] = []
        for segment in DayRoute.segments(of: ordered) {
            var run: [CGPoint] = []
            for point in segment {
                guard let speed = DisplayedPoints.plausibleSpeed(of: point) else {
                    if !run.isEmpty { runs.append(run); run = [] }
                    continue
                }
                let hours = point.timestamp.timeIntervalSince(start) / 3600
                run.append(CGPoint(x: hours, y: DayFormat.speedValue(speed, locale: locale)))
                samples.append(Sample(hours: hours, metresPerSecond: speed))
            }
            if !run.isEmpty { runs.append(run) }
        }
        let known = runs.flatMap { $0 }
        guard let maxY = known.map(\.y).max(), let maxX = known.map(\.x).max() else { return nil }
        let top = niceCeiling(maxY)
        let xTop = max(maxX, 1.0 / 60)
        let offset = first.utcOffsetMinutes
        let readable = samples
        return TTSeriesCanvas.Model(
            series: [TTSeriesCanvas.Series(id: "speed", runs: runs, role: .motion)],
            xDomain: 0...xTop,
            primaryDomain: 0...top,
            gridLineCount: 3,
            accessibilitySummary: String(
                format: "Speed over the day, highest %.0f %@ over %.1f hours.", maxY,
                DayFormat.speedUnitSpoken(locale: locale), maxX),
            yLabels: (0..<3).map { number(top * Double($0) / 2, locale: locale) },
            xLabels: [0, xTop / 2, xTop].map {
                TTSeriesCanvas.AxisLabel(
                    position: $0, text: DayFormat.clock(start.addingTimeInterval($0 * 3600), offsetMinutes: offset, locale: locale))
            },
            readout: { hours in
                guard let near = nearest(to: hours, in: readable), abs(near.hours - hours) <= readoutReachHours else { return nil }
                let time = DayFormat.clock(
                    start.addingTimeInterval(near.hours * 3600), offsetMinutes: offset, locale: locale)
                return "\(time), \(DayFormat.speed(near.metresPerSecond, locale: locale))"
            })
    }

    /// The next round number above `value` (10, 20, 50, 100 ... in the chart's unit), at least 10.
    static func niceCeiling(_ value: Double) -> Double {
        for step in [10.0, 20, 50, 100, 150, 200, 300, 500] where value <= step { return step }
        return (value / 100).rounded(.up) * 100
    }

    private static func number(_ value: Double, locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }

    /// The sample closest to `hours` in time-ordered `samples`.
    private static func nearest(to hours: Double, in samples: [Sample]) -> Sample? {
        var low = 0
        var high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].hours < hours { low = mid + 1 } else { high = mid }
        }
        let after = low < samples.count ? samples[low] : nil
        let before = low > 0 ? samples[low - 1] : nil
        switch (before, after) {
        case let (before?, after?): return hours - before.hours <= after.hours - hours ? before : after
        case let (before?, nil): return before
        case let (nil, after?): return after
        case (nil, nil): return nil
        }
    }
}

/// Display strings for the day's figures, in the locale's units: miles and mph where the locale
/// uses them (the same rule as the map's speed legend, `MapSpeedLegend`), kilometres otherwise.
public enum DayFormat {
    private static let metresPerMile = 1609.344
    private static let yardsPerMetre = 1.0936133
    private static let feetPerMetre = 3.2808399

    /// The rule of `MapSpeedLegend.usesMiles`; a test keeps the two in step.
    public static func usesMiles(_ locale: Locale = .autoupdatingCurrent) -> Bool {
        locale.measurementSystem == .us || locale.measurementSystem == .uk
    }

    public static func distance(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        guard usesMiles(locale) else {
            return metres.rounded() < 1000
                ? "\(whole(metres, locale)) m" : "\(tenths(metres / 1000, locale)) km"
        }
        if metres / metresPerMile < 0.1 {
            return locale.measurementSystem == .us
                ? "\(whole(metres * feetPerMetre, locale)) ft" : "\(whole(metres * yardsPerMetre, locale)) yd"
        }
        return "\(tenths(metres / metresPerMile, locale)) mi"
    }

    public static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600, minutes = total % 3600 / 60
        return hours > 0 ? "\(hours) h \(minutes) min" : "\(minutes) min"
    }

    public static func speed(_ metresPerSecond: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let metresPerSecond else { return "-" }
        return "\(whole(speedValue(metresPerSecond, locale: locale), locale)) \(speedUnit(locale: locale))"
    }

    /// A speed in the locale's road unit, as a number.
    public static func speedValue(_ metresPerSecond: Double, locale: Locale = .autoupdatingCurrent) -> Double {
        let unit: UnitSpeed = usesMiles(locale) ? .milesPerHour : .kilometersPerHour
        return Measurement(value: metresPerSecond, unit: UnitSpeed.metersPerSecond).converted(to: unit).value
    }

    /// Fixed road-sign symbol, as on the map legend.
    public static func speedUnit(locale: Locale = .autoupdatingCurrent) -> String {
        usesMiles(locale) ? "mph" : "km/h"
    }

    /// The unit in words, for VoiceOver.
    public static func speedUnitSpoken(locale: Locale = .autoupdatingCurrent) -> String {
        usesMiles(locale) ? "miles per hour" : "kilometres per hour"
    }

    /// The time of day of `date` at a UTC offset, in the locale's 12 or 24 hour style.
    public static func clock(_ date: Date, offsetMinutes: Int, locale: Locale = .autoupdatingCurrent) -> String {
        let zone = TimeZone(secondsFromGMT: offsetMinutes * 60) ?? .gmt
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: zone))
    }

    private static func whole(_ value: Double, _ locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }

    private static func tenths(_ value: Double, _ locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }
}
