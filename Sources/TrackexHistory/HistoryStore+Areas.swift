import Foundation
import TrackexCore
import TrackexStore

extension HistoryStore {
    /// A summary carries no points, so an area tombstone its reply does not reflect yet (pending, or
    /// confirmed after the request) is applied by summing that day again from its scrubbed detail, as the
    /// hub sums it: totals and Fastest never count a removed point. Only days the circle can touch are
    /// summed again: those whose cached track comes near it or that have no cached track to tell. A day
    /// whose detail cannot be read is left out rather than shown with the removed points in it.
    func summariesScrubbedOfAreas(_ entry: CacheEntry<DaySummaryRecord>) async throws -> [DaySummary] {
        let scrub = TombstoneScrub(tombstones: try await store.historyTombstones())
        var geometry: [LocalDay: [[Coordinate]]]?
        var result: [DaySummary] = []
        for page in entry.pages {
            for item in page.items {
                let circles = scrub.areaClips(for: item.date, requestedAt: page.requestedAt)
                guard !circles.isEmpty else {
                    result.append(item.value)
                    continue
                }
                if geometry == nil { geometry = cachedTrackVertices() }
                if let lines = geometry?[item.date], !Self.comesNear(lines, circles) {
                    result.append(item.value)
                    continue
                }
                guard let detail = try? await day(item.date), !detail.value.points.isEmpty else { continue }
                var stats = DayStats(points: DisplayedPoints.displayed(detail.value.points))
                stats.pointCount = detail.value.points.count
                result.append(DaySummary(
                    date: item.date, distanceMetres: stats.distanceMetres, durationSeconds: Int(stats.durationSeconds),
                    maxSpeed: stats.maxSpeed, pointCount: stats.pointCount))
            }
        }
        return result
    }

    /// Every cached track line by day, from every cached track query (any period and level).
    func cachedTrackVertices() -> [LocalDay: [[Coordinate]]] {
        var result: [LocalDay: [[Coordinate]]] = [:]
        for key in cache.keys() {
            guard case .tracks = key, let entry: CacheEntry<DayTrackRecord> = cache.load(key) else { continue }
            for track in entry.items {
                result[track.date, default: []] += track.lines.map(\.coordinates)
            }
        }
        return result
    }

    /// Slack beyond a circle's radius for the coarse simplified tracks (the coarsest tolerance and more).
    static let areaSlackMetres: Double = 2_000

    /// A line passes within a circle's radius plus `areaSlackMetres` (a clipped line ends on the circle).
    static func comesNear(_ lines: [[Coordinate]], _ circles: [ZoneCircle]) -> Bool {
        circles.contains { circle in
            let wide = ZoneCircle(centre: circle.centre, radiusMetres: circle.radiusMetres + areaSlackMetres)
            return lines.contains { line in
                guard let first = line.first else { return false }
                if line.count == 1 { return CircleClip.crosses(from: first, to: first, circle: wide) }
                return zip(line, line.dropFirst()).contains { CircleClip.crosses(from: $0, to: $1, circle: wide) }
            }
        }
    }
}
