import Foundation
import TrackexCore

/// Pending points as day tracks for the map. Runs break at stored segment starts, source changes,
/// visit points, gaps over five minutes, jumps over 5 km and edges that cross an area purged after both points.
enum PendingTracks {
    static let maxGapSeconds: TimeInterval = 300
    static let maxJumpMetres: Double = 5_000

    static func days(from points: [Point], scrub: TombstoneScrub = TombstoneScrub(tombstones: [])) -> [DayTrack] {
        let byDay = Dictionary(grouping: scrub.pending(points), by: \.day)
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
                // A visit point ends the run and is never drawn (`RouteSegments`); visits alone make no line.
                if RouteSegments.isVisitMarker(point) {
                    close()
                    continue
                }
                if let last = run.last,
                   point.breakBefore || last.source != point.source
                    || point.timestamp.timeIntervalSince(last.timestamp) > maxGapSeconds
                    || last.distance(to: point) > maxJumpMetres
                    || scrub.crossesDeletedArea(from: last, to: point) {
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
