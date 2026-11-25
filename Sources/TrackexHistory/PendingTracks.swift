import Foundation
import TrackexCore

/// The phone's points not uploaded yet as day tracks for the map: one line per run of points, broken
/// where the source changes, the gap is over five minutes or the jump is over 5 km (the hub's longest
/// drawn segment).
enum PendingTracks {
    static let maxGapSeconds: TimeInterval = 300
    static let maxJumpMetres: Double = 5_000

    static func days(from points: [Point]) -> [DayTrack] {
        let byDay = Dictionary(grouping: points, by: \.day)
        return byDay.keys.sorted().map { day in
            let sorted = byDay[day, default: []].sorted { $0.timestamp < $1.timestamp }
            var lines: [TrackLine] = []
            var run: [Point] = []
            func close() {
                if run.count >= 2 {
                    let speeds = run.compactMap { DisplayedPoints.plausibleSpeed(of: $0) }
                    lines.append(TrackLine(
                        coordinates: run.map(\.coordinate), source: run[0].source,
                        meanSpeed: speeds.isEmpty ? nil : speeds.reduce(0, +) / Double(speeds.count), visits: 1))
                }
                run = []
            }
            for point in sorted {
                if let last = run.last,
                   last.source != point.source || point.timestamp.timeIntervalSince(last.timestamp) > maxGapSeconds
                    || last.distance(to: point) > maxJumpMetres {
                    close()
                }
                run.append(point)
            }
            close()
            return DayTrack(date: day, lines: lines)
        }
        .filter { !$0.lines.isEmpty }
    }
}
