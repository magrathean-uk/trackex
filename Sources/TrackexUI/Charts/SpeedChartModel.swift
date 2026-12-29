import Foundation
import SwiftUI
import TrackexCore

/// Builds the speed-over-time chart of a day for `TrackexSeriesCanvas`. x is hours since the day's first
/// point, y is the locale's road speed unit (km/h, or mph in a miles locale). Segments and unknown
/// or implausible speeds split the series into runs, never a line across missing data.
public enum SpeedChartModel {
    /// A lone sample (a run of one, drawn as a dot) is read only this close to it. Anywhere else off a drawn line
    /// a scrub reads nothing: a gap is a gap however short.
    private static let loneReachHours = 10.0 / 3600

    fileprivate struct Sample: Sendable {
        let hours: Double
        let point: Point
        var metresPerSecond: Double { point.speed }
        /// The point's own UTC offset, so a day that crosses a clock change or a zone reads right.
        var utcOffsetMinutes: Int { point.utcOffsetMinutes }
    }

    /// The day's readable samples, a run for each drawn run. One object holds them for the chart's readout and for the
    /// mark on the Day map, so both always speak of the same moment, and the samples go when both let go of it.
    final class Readings: Sendable {
        fileprivate let runs: [[Sample]]

        fileprivate init(runs: [[Sample]]) { self.runs = runs }

        /// The point a scrub at `hours` reads.
        func point(at hours: Double) -> Point? { SpeedChartModel.reading(at: hours, in: runs)?.point }
    }

    struct Prepared: Sendable {
        let chart: TrackexSeriesCanvas.Model
        let readings: Readings
    }

    /// Nil when no point has a known speed, so the screen shows an empty state rather than a flat line.
    public static func make(points: [Point], locale: Locale = .autoupdatingCurrent) -> TrackexSeriesCanvas.Model? {
        prepare(points: points, locale: locale)?.chart
    }

    static func prepare(points: [Point], locale: Locale) -> Prepared? {
        // The earliest point starts the axis, whatever its kind or speed; the first of several at that time.
        guard let first = points.min(by: { $0.timestamp < $1.timestamp }) else { return nil }
        let start = first.timestamp
        let plot = plotted(points, start: start, locale: locale)
        // The runs follow each other in time, so the last sample is the latest.
        guard let maxX = plot.runSamples.last?.last?.hours else { return nil }
        let maxY = plot.maxY, changesOffset = plot.changesOffset
        let top = niceCeiling(maxY)
        let xTop = max(maxX, 1.0 / 60)
        let readings = Readings(runs: plot.runSamples)
        let chart = TrackexSeriesCanvas.Model(
            series: [TrackexSeriesCanvas.Series(id: "speed", runs: plot.runs, role: .motion, segmentColours: plot.colours)],
            xDomain: 0...xTop,
            primaryDomain: 0...top,
            gridLineCount: 3,
            accessibilitySummary: String(
                format: "Speed over the day, highest %.0f %@ over %.1f hours.", maxY,
                DayFormat.speedUnitSpoken(locale: locale), maxX),
            yLabels: (0..<3).map { number(top * Double($0) / 2, locale: locale) },
            xLabels: xLabels(
                domainEnd: xTop, start: start, runs: plot.runSamples, fallbackOffset: first.utcOffsetMinutes, locale: locale),
            readout: { hours in
                // Only inside a drawn run, snapped to that run's own samples; a lone sample reads only beside itself.
                guard let near = reading(at: hours, in: readings.runs) else { return nil }
                var time = DayFormat.clock(
                    start.addingTimeInterval(near.hours * 3600), offsetMinutes: near.utcOffsetMinutes, locale: locale)
                // A day with a clock change can read one wall-clock time twice: name the offset then.
                if changesOffset { time += " " + DayFormat.offsetName(minutes: near.utcOffsetMinutes) }
                return "\(time), \(DayFormat.speed(near.metresPerSecond, locale: locale))"
            })
        return Prepared(chart: chart, readings: readings)
    }

    /// The day's runs in chart units, each stretch's band colour and each run's readable samples, with the highest
    /// value and whether the readable samples' UTC offset changes. Segments and unknown or implausible speeds end a
    /// run. `points` may come in any order: the split into segments puts them in time order.
    private static func plotted(_ points: [Point], start: Date, locale: Locale) -> Plotted {
        let unit = DayFormat.roadSpeedUnit(locale)
        var plot = Plotted()
        var firstOffset: Int?
        for segment in DayRoute.segments(of: points) {
            var run: [CGPoint] = []
            var runColours: [Color] = []
            var samples: [Sample] = []
            var previous: Double?
            func close() {
                if !run.isEmpty { plot.runs.append(run); plot.colours.append(runColours); plot.runSamples.append(samples) }
                run = []; runColours = []; samples = []
            }
            for point in segment {
                guard let speed = DisplayedPoints.plausibleSpeed(of: point) else {
                    close()
                    previous = nil
                    continue
                }
                let hours = point.timestamp.timeIntervalSince(start) / 3600
                let value = DayFormat.speedValue(speed, in: unit)
                // Each stretch takes the band of its mean speed, as on the route (principle 2, N6).
                if let previous { runColours.append(bandColour((previous + speed) / 2)) }
                previous = speed
                run.append(CGPoint(x: hours, y: value))
                samples.append(Sample(hours: hours, point: point))
                plot.maxY = max(plot.maxY, value)
                if point.utcOffsetMinutes != firstOffset ?? point.utcOffsetMinutes { plot.changesOffset = true }
                firstOffset = firstOffset ?? point.utcOffsetMinutes
            }
            close()
        }
        return plot
    }

    private struct Plotted {
        var runs: [[CGPoint]] = []
        var colours: [[Color]] = []
        var runSamples: [[Sample]] = []
        var maxY = 0.0
        var changesOffset = false
    }

    /// The sample a scrub at `hours` reads: the nearest of the run that holds `hours` (a drawn run of two or more
    /// samples), or a lone sample the scrub is beside. Nil in a gap, so a reading never comes from another run.
    private static func reading(at hours: Double, in runs: [[Sample]]) -> Sample? {
        // The last run starting at or before `hours`, and the one after it for a lone sample just ahead.
        var low = 0, high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if let first = runs[mid].first, first.hours <= hours { low = mid + 1 } else { high = mid }
        }
        for index in [low - 1, low] where runs.indices.contains(index) {
            let run = runs[index]
            guard let first = run.first, let last = run.last else { continue }
            if run.count > 1 {
                if first.hours...last.hours ~= hours { return nearest(to: hours, in: run) }
            } else if abs(first.hours - hours) <= loneReachHours {
                return first
            }
        }
        return nil
    }

    /// The route colour of a speed: its band, or the glow for an unknown band.
    private static func bandColour(_ metresPerSecond: Double) -> Color {
        TrackexRoute.band(for: metresPerSecond).map { Color.speedBandColours[$0.rawValue] } ?? .routeGlow
    }

    private typealias Tick = (label: TrackexSeriesCanvas.AxisLabel, offset: Int)

    /// Clock labels at the start, middle and end of the domain, each in the UTC offset of the sample
    /// nearest to it. On a domain so short that labels repeat, the middle one is dropped first.
    private static func xLabels(
        domainEnd: Double, start: Date, runs: [[Sample]], fallbackOffset: Int, locale: Locale
    ) -> [TrackexSeriesCanvas.AxisLabel] {
        let all = [0, domainEnd / 2, domainEnd].map { position -> Tick in
            // The start label is the first point's own clock, known speed or not.
            let offset = position <= 0 ? fallbackOffset : nearest(to: position, inRuns: runs)?.utcOffsetMinutes ?? fallbackOffset
            let text = DayFormat.clock(start.addingTimeInterval(position * 3600), offsetMinutes: offset, locale: locale)
            return (TrackexSeriesCanvas.AxisLabel(position: position, text: text), offset)
        }
        // A repeat is the same time on the clock at the same offset; after the clocks go back, the same wall-clock
        // time at another offset is a different moment and stays.
        func repeats(_ a: Tick, _ b: Tick) -> Bool {
            a.label.text == b.label.text && a.offset == b.offset
        }
        let (first, middle, last) = (all[0], all[1], all[2])
        var labels = [first.label]
        if !repeats(middle, first), !repeats(middle, last) { labels.append(middle.label) }
        if !repeats(last, first) { labels.append(last.label) }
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

    /// The sample closest to `hours` in all `runs`, which follow each other in time.
    private static func nearest(to hours: Double, inRuns runs: [[Sample]]) -> Sample? {
        guard let index = runs.firstIndex(where: { ($0.last?.hours ?? 0) >= hours }) else { return runs.last?.last }
        // Ahead of a run's first sample, the one before `hours` is the last of the run before.
        if index > 0, let before = runs[index - 1].last, let after = runs[index].first, after.hours >= hours {
            return hours - before.hours <= after.hours - hours ? before : after
        }
        return nearest(to: hours, in: runs[index])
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

    /// One rule for every surface (Days rows, records and Day details): whole minutes rounded down, "<1 min" below
    /// a minute, and an hour with no minutes left as "1 h".
    public static func duration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0 min" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600, minutes = total % 3600 / 60
        if hours == 0 { return minutes == 0 ? "<1 min" : "\(minutes) min" }
        return minutes == 0 ? "\(hours) h" : "\(hours) h \(minutes) min"
    }

    /// `duration` in words, for VoiceOver: "1 hour 15 minutes", "1 hour", "1 minute".
    public static func durationSpoken(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0 minutes" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600, minutes = total % 3600 / 60
        let minuteWords = minutes == 1 ? "1 minute" : "\(minutes) minutes"
        guard hours > 0 else { return minutes == 0 ? "less than a minute" : minuteWords }
        let hourWords = hours == 1 ? "1 hour" : "\(hours) hours"
        return minutes == 0 ? hourWords : "\(hourWords) \(minuteWords)"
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
        speedValue(metresPerSecond, in: roadSpeedUnit(locale))
    }

    /// The locale's road unit, for a caller that converts many speeds and need ask for it only once.
    static func roadSpeedUnit(_ locale: Locale) -> UnitSpeed { usesMiles(locale) ? .milesPerHour : .kilometersPerHour }

    static func speedValue(_ metresPerSecond: Double, in unit: UnitSpeed) -> Double {
        Measurement(value: metresPerSecond, unit: UnitSpeed.metersPerSecond).converted(to: unit).value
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

    /// A UTC offset as "UTC", "UTC+1" or "UTC-3:30", to tell one wall-clock time from its repeat at a clock change.
    public static func offsetName(minutes: Int) -> String {
        guard minutes != 0 else { return "UTC" }
        let sign = minutes < 0 ? "-" : "+"
        let hours = abs(minutes) / 60, rest = abs(minutes) % 60
        return "UTC\(sign)\(hours)" + (rest == 0 ? "" : ":" + String(format: "%02d", rest))
    }

    private static func whole(_ value: Double, _ locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }

    private static func tenths(_ value: Double, _ locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }
}
