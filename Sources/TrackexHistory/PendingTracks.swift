import Foundation
import TrackexCore

/// Pending points as day tracks for the map: the displayed points cut by the one rule (`RouteSegments`, as the hub
/// and the Day screen), then at the map's own two breaks: jumps over 5 km and edges that cross an area purged
/// after both points.
enum PendingTracks {
    static let maxJumpMetres: Double = 5_000

    static func days(from points: [Point], scrub: TombstoneScrub = TombstoneScrub(tombstones: [])) -> [DayTrack] {
        let byDay = Dictionary(grouping: scrub.pending(points), by: \.day)
        return byDay.keys.sorted().map { day in
            let segments = RouteSegments.split(DisplayedPoints.displayed(byDay[day, default: []]))
            let lines = segments.flatMap { runs(of: $0, scrub: scrub) }.filter { $0.count >= 2 }.map { run -> TrackLine in
                let speeds = run.compactMap { DisplayedPoints.plausibleSpeed(of: $0) }
                return TrackLine(
                    coordinates: run.map(\.coordinate), source: run[0].source,
                    meanSpeed: speeds.isEmpty ? nil : speeds.reduce(0, +) / Double(speeds.count), visits: 1)
            }
            return DayTrack(date: day, lines: lines)
        }
        .filter { !$0.lines.isEmpty }
    }

    /// One segment cut further at the map's own two breaks.
    private static func runs(of segment: [Point], scrub: TombstoneScrub) -> [[Point]] {
        var runs: [[Point]] = []
        var run: [Point] = []
        for point in segment {
            if let last = run.last,
               last.distance(to: point) > maxJumpMetres || scrub.crossesDeletedArea(from: last, to: point) {
                runs.append(run)
                run = []
            }
            run.append(point)
        }
        return runs + [run]
    }
}
