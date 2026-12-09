import Foundation
import SwiftUI
import TrackexCore

/// Builds the speed-over-time chart of a day for `TrackexSeriesCanvas`. x is hours since the day's first
/// point, y is the locale's road speed unit (km/h, or mph in a miles locale). Segments and unknown
/// or implausible speeds split the series into runs, never a line across missing data.
public enum SpeedChartModel {
    public static let metresPerSecondToKmh = 3.6

    /// Off a drawn line, a scrub still reads a sample this close (a lone point is a sample but draws no line).
    private static let readoutReachHours = 1.0 / 60

    private struct Sample: Sendable {
        let hours: Double
        let metresPerSecond: Double
        /// The point's own UTC offset, so a day that crosses a clock change or a zone reads right.
        let utcOffsetMinutes: Int
    }

    /// Nil when no point has a known speed, so the screen shows an empty state rather than a flat line.
    public static func make(points: [Point], locale: Locale = .autoupdatingCurrent) -> TrackexSeriesCanvas.Model? {
        let ordered = points.sorted { $0.timestamp < $1.timestamp }
        guard let first = ordered.first else { return nil }
        let start = first.timestamp
        let plot = plotted(ordered, start: start, locale: locale)
        let runs = plot.runs, colours = plot.colours, samples = plot.samples
        let known = runs.flatMap { $0 }
        guard let maxY = known.map(\.y).max(), let maxX = known.map(\.x).max() else { return nil }
        let top = niceCeiling(maxY)
        let xTop = max(maxX, 1.0 / 60)
        let readable = samples
        // Where a line is drawn (a run of two or more samples) the scrub reads the nearest sample;
        // inside a gap between runs it reads nothing.
        let drawn: [ClosedRange<Double>] = runs.compactMap { run in
            guard run.count > 1, let low = run.first?.x, let high = run.last?.x, low <= high else { return nil }
            return low...high
        }
        let fallbackOffset = first.utcOffsetMinutes
        return TrackexSeriesCanvas.Model(
            series: [TrackexSeriesCanvas.Series(id: "speed", runs: runs, role: .motion, segmentColours: colours)],
            xDomain: 0...xTop,
            primaryDomain: 0...top,
            gridLineCount: 3,
            accessibilitySummary: String(
                format: "Speed over the day, highest %.0f %@ over %.1f hours.", maxY,
                DayFormat.speedUnitSpoken(locale: locale), maxX),
            yLabels: (0..<3).map { number(top * Double($0) / 2, locale: locale) },
            xLabels: xLabels(
                domainEnd: xTop, start: start, samples: readable, fallbackOffset: fallbackOffset, locale: locale),
            readout: { hours in
                guard let near = nearest(to: hours, in: readable),
                      drawn.contains(where: { $0.contains(hours) }) || abs(near.hours - hours) <= readoutReachHours
                else { return nil }
                let time = DayFormat.clock(
                    start.addingTimeInterval(near.hours * 3600), offsetMinutes: near.utcOffsetMinutes, locale: locale)
                return "\(time), \(DayFormat.speed(near.metresPerSecond, locale: locale))"
            })
    }

    /// The day's runs in chart units, each stretch's band colour and the readable samples. Segments and unknown
    /// or implausible speeds end a run.
    private static func plotted(
        _ ordered: [Point], start: Date, locale: Locale
    ) -> Plotted {
        var runs: [[CGPoint]] = []
        var colours: [[Color]] = []
        var samples: [Sample] = []
        for segment in DayRoute.segments(of: ordered) {
            var run: [CGPoint] = []
            var runColours: [Color] = []
            var previous: Double?
            for point in segment {
                guard let speed = DisplayedPoints.plausibleSpeed(of: point) else {
                    if !run.isEmpty { runs.append(run); colours.append(runColours); run = []; runColours = [] }
                    previous = nil
                    continue
                }
                let hours = point.timestamp.timeIntervalSince(start) / 3600
                // Each stretch takes the band of its mean speed, as on the route (principle 2, N6).
                if let previous { runColours.append(bandColour((previous + speed) / 2)) }
                previous = speed
                run.append(CGPoint(x: hours, y: DayFormat.speedValue(speed, locale: locale)))
                samples.append(Sample(hours: hours, metresPerSecond: speed, utcOffsetMinutes: point.utcOffsetMinutes))
            }
            if !run.isEmpty { runs.append(run); colours.append(runColours) }
        }
        return Plotted(runs: runs, colours: colours, samples: samples)
    }

    private struct Plotted {
        let runs: [[CGPoint]]
        let colours: [[Color]]
        let samples: [Sample]
    }

    /// The route colour of a speed: its band, or the glow for an unknown band.
    private static func bandColour(_ metresPerSecond: Double) -> Color {
        TrackexRoute.band(for: metresPerSecond).map { Color.speedBandColours[$0.rawValue] } ?? .routeGlow
    }

    /// Clock labels at the start, middle and end of the domain, each in the UTC offset of the sample
    /// nearest to it. On a domain so short that labels repeat, the middle one is dropped first.
    private static func xLabels(
        domainEnd: Double, start: Date, samples: [Sample], fallbackOffset: Int, locale: Locale
    ) -> [TrackexSeriesCanvas.AxisLabel] {
        let all = [0, domainEnd / 2, domainEnd].map { position -> TrackexSeriesCanvas.AxisLabel in
            let offset = nearest(to: position, in: samples)?.utcOffsetMinutes ?? fallbackOffset
            let text = DayFormat.clock(start.addingTimeInterval(position * 3600), offsetMinutes: offset, locale: locale)
            return TrackexSeriesCanvas.AxisLabel(position: position, text: text)
        }
        let (first, middle, last) = (all[0], all[1], all[2])
        var labels = [first]
        if middle.text != first.text, middle.text != last.text { labels.append(middle) }
        if last.text != first.text { labels.append(last) }
        return labels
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
/// uses them (the same rule as the map's speed legend, `MapSpeedLegend`), kilometres otherwise. The app has
/// no units setting of its own: Days, Day details and the map all follow the region through this type.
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
        // An empty total keeps the road unit; "0 yd" or "0 ft" would read as a different scale.
        if metres < 0.5 { return "\(whole(0, locale)) mi" }
        if metres / metresPerMile < 0.1 {
            return locale.measurementSystem == .us
                ? "\(whole(metres * feetPerMetre, locale)) ft" : "\(whole(metres * yardsPerMetre, locale)) yd"
        }
        return "\(tenths(metres / metresPerMile, locale)) mi"
    }

    /// `distance` in words, for VoiceOver: "7.7 miles", "250 metres", "1.0 kilometre".
    public static func distanceSpoken(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        func words(_ text: String, _ singular: String, _ plural: String) -> String {
            "\(text) \(text == "1" || text == "1.0" ? singular : plural)"
        }
        guard usesMiles(locale) else {
            return metres.rounded() < 1000
                ? words(whole(metres, locale), "metre", "metres")
                : words(tenths(metres / 1000, locale), "kilometre", "kilometres")
        }
        if metres < 0.5 { return "\(whole(0, locale)) miles" }
        if metres / metresPerMile < 0.1 {
            return locale.measurementSystem == .us
                ? words(whole(metres * feetPerMetre, locale), "foot", "feet")
                : words(whole(metres * yardsPerMetre, locale), "yard", "yards")
        }
        return words(tenths(metres / metresPerMile, locale), "mile", "miles")
    }

    public static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600, minutes = total % 3600 / 60
        return hours > 0 ? "\(hours) h \(minutes) min" : "\(minutes) min"
    }

    /// `duration` in words, for VoiceOver: "1 hour 15 minutes", "1 minute".
    public static func durationSpoken(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600, minutes = total % 3600 / 60
        let minuteWords = minutes == 1 ? "1 minute" : "\(minutes) minutes"
        guard hours > 0 else { return minuteWords }
        return "\(hours == 1 ? "1 hour" : "\(hours) hours") \(minuteWords)"
    }

    /// A dash when no speed is known: nil, or Core Location's negative "invalid" value.
    public static func speed(_ metresPerSecond: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let metresPerSecond, metresPerSecond >= 0 else { return "-" }
        return "\(whole(speedValue(metresPerSecond, locale: locale), locale)) \(speedUnit(locale: locale))"
    }

    /// A speed as VoiceOver reads it: the unit in words, and "not available" instead of the dash.
    public static func speedSpoken(_ metresPerSecond: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let metresPerSecond, metresPerSecond >= 0 else { return "not available" }
        return "\(whole(speedValue(metresPerSecond, locale: locale), locale)) \(speedUnitSpoken(locale: locale))"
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
