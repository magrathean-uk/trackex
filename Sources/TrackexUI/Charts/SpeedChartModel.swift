import Foundation
import SwiftUI
import TrackexCore

/// Builds the speed-over-time chart of a day for `TTSeriesCanvas`. x is hours since the day's first
/// point, y is km/h. Segments and unknown speeds split the series into runs, never a line across
/// missing data.
public enum SpeedChartModel {
    public static let metresPerSecondToKmh = 3.6

    /// Nil when no point has a known speed, so the screen shows an empty state rather than a flat line.
    public static func make(points: [Point]) -> TTSeriesCanvas.Model? {
        let ordered = points.sorted { $0.timestamp < $1.timestamp }
        guard let start = ordered.first?.timestamp else { return nil }
        var runs: [[CGPoint]] = []
        for segment in DayRoute.segments(of: ordered) {
            var run: [CGPoint] = []
            for point in segment {
                if point.speed < 0 {
                    if !run.isEmpty { runs.append(run); run = [] }
                    continue
                }
                run.append(CGPoint(
                    x: point.timestamp.timeIntervalSince(start) / 3600,
                    y: point.speed * metresPerSecondToKmh))
            }
            if !run.isEmpty { runs.append(run) }
        }
        let known = runs.flatMap { $0 }
        guard let maxY = known.map(\.y).max(), let maxX = known.map(\.x).max() else { return nil }
        let top = niceCeiling(maxY)
        return TTSeriesCanvas.Model(
            series: [TTSeriesCanvas.Series(id: "speed", runs: runs, role: .motion)],
            xDomain: 0...max(maxX, 1.0 / 60),
            primaryDomain: 0...top,
            gridLineCount: 4,
            accessibilitySummary: String(
                format: "Speed over the day, highest %.0f kilometres per hour over %.1f hours.", maxY, maxX))
    }

    /// The next round number above `value` (10, 20, 50, 100 ... km/h), at least 10.
    static func niceCeiling(_ value: Double) -> Double {
        for step in [10.0, 20, 50, 100, 150, 200, 300, 500] where value <= step { return step }
        return (value / 100).rounded(.up) * 100
    }
}

/// Display strings for the day's figures.
public enum DayFormat {
    public static func distance(_ metres: Double) -> String {
        metres < 1000 ? String(format: "%.0f m", metres) : String(format: "%.1f km", metres / 1000)
    }

    public static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600, minutes = total % 3600 / 60
        return hours > 0 ? "\(hours) h \(minutes) min" : "\(minutes) min"
    }

    public static func speed(_ metresPerSecond: Double?) -> String {
        guard let metresPerSecond else { return "-" }
        return String(format: "%.0f km/h", metresPerSecond * SpeedChartModel.metresPerSecondToKmh)
    }
}
