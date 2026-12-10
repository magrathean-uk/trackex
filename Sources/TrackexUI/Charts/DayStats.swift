import Foundation
import TrackexCore

/// Route segments of a day's points and the lines the glow renderer draws.
public enum DayRoute {
    /// Splits points into route segments by interface 3 (`RouteSegments.split`).
    public static func segments(of points: [Point]) -> [[Point]] { RouteSegments.split(points) }

    /// The day's lines: each segment of at least two points is cut into stretches whose edges fall
    /// on the same speed band, one line per stretch with the stretch's mean speed, so the
    /// route changes colour along its way (DEC-017: mean speed per line, no per-coordinate speed).
    /// Neighbouring stretches share their boundary point, so the route stays continuous.
    ///
    /// A stretch starting or ending at a point the scrub cut (`cutBefore`, `cutAfter`) carries the deleted areas that
    /// apply to that point in `cutAt`, so the renderer ends it flat and keeps its halo out of them (APP-06); any
    /// stretch also carries the older areas it comes near (`TrackLine.masked(by:)`).
    public static func lines(of points: [Point], areas: [PurgedArea] = []) -> [TrackLine] {
        segments(of: points).flatMap { segment in
            stretches(of: segment).map { stretch in
                var cutAt: [ZoneCircle] = []
                for end in [stretch[0].cutBefore ? stretch[0] : nil, stretch[stretch.count - 1].cutAfter ? stretch.last : nil]
                    .compactMap({ $0 }) {
                    cutAt += areas.filter { end.timestamp < $0.deletedAt && !cutAt.contains($0.circle) }.map(\.circle)
                }
                // A stretch older than an area it comes near keeps out of it too, cut there or not (APP-06).
                return TrackLine(
                    coordinates: stretch.map(\.coordinate), source: stretch[0].source,
                    meanSpeed: meanSpeed(of: stretch), visits: 1, cutAt: cutAt
                ).masked(by: areas.filter { stretch[0].timestamp < $0.deletedAt }.map(\.circle))
            }
        }
    }

    /// Stretches shorter than this are merged into a neighbour, so a speed hovering on the edge of a
    /// speed band does not flicker along the route.
    static let minimumStretchSeconds: TimeInterval = 30

    /// Runs of consecutive edges of one segment on the same speed band, short runs merged into the
    /// longer neighbour; empty below two points. Neighbouring stretches share their boundary point.
    static func stretches(of segment: [Point]) -> [[Point]] {
        mergingShortStretches(runs(of: segment))
    }

    /// Runs of consecutive edges of one segment on the same speed band, before any merging.
    static func runs(of segment: [Point]) -> [[Point]] {
        guard segment.count >= 2 else { return [] }
        var result: [[Point]] = []
        var current = [segment[0]]
        var currentBand: SpeedBand?
        for (a, b) in zip(segment, segment.dropFirst()) {
            let band = speedBand(from: a, to: b)
            if current.count >= 2, band != currentBand {
                result.append(current)
                current = [a]
            }
            currentBand = band
            current.append(b)
        }
        result.append(current)
        return result
    }

    /// Repeatedly folds the shortest stretch under `minimumStretchSeconds` into its longer neighbour,
    /// until none is short or one stretch is left. Ties go to the earliest stretch, and a tie between
    /// the neighbours goes to the earlier one. A min-heap with lazy invalidation and a linked list of
    /// neighbours keep this linear-logarithmic, however many runs a dense route has.
    static func mergingShortStretches(_ runs: [[Point]]) -> [[Point]] {
        let count = runs.count
        guard count > 1 else { return runs }
        // Each live stretch covers runs lo...hi, which share their boundary points.
        var lo = Array(0..<count), hi = Array(0..<count)
        var previous = (0..<count).map { $0 - 1 }
        var next = (0..<count).map { $0 + 1 < count ? $0 + 1 : -1 }
        var alive = [Bool](repeating: true, count: count)
        var version = [Int](repeating: 0, count: count)
        func seconds(_ node: Int) -> TimeInterval {
            guard let first = runs[lo[node]].first, let last = runs[hi[node]].last else { return 0 }
            return last.timestamp.timeIntervalSince(first.timestamp)
        }
        var heap = StretchHeap()
        for node in 0..<count where seconds(node) < minimumStretchSeconds {
            heap.push(StretchHeap.Item(seconds: seconds(node), node: node, version: 0))
        }
        var remaining = count
        while remaining > 1, let item = heap.pop() {
            let shortest = item.node
            guard alive[shortest], version[shortest] == item.version else { continue }
            let before = previous[shortest] >= 0 ? seconds(previous[shortest]) : -1
            let after = next[shortest] >= 0 ? seconds(next[shortest]) : -1
            let target: Int
            if before >= after {
                target = previous[shortest]
                hi[target] = hi[shortest]
            } else {
                target = next[shortest]
                lo[target] = lo[shortest]
            }
            alive[shortest] = false
            remaining -= 1
            if previous[shortest] >= 0 { next[previous[shortest]] = next[shortest] }
            if next[shortest] >= 0 { previous[next[shortest]] = previous[shortest] }
            version[target] += 1
            if seconds(target) < minimumStretchSeconds {
                heap.push(StretchHeap.Item(seconds: seconds(target), node: target, version: version[target]))
            }
        }
        var result: [[Point]] = []
        for node in 0..<count where alive[node] {
            var stretch = runs[lo[node]]
            for run in lo[node] + 1..<hi[node] + 1 { stretch += runs[run].dropFirst() }
            result.append(stretch)
        }
        return result
    }

    /// Distance over time of a stretch, metres per second; nil without any duration.
    private static func meanSpeed(of stretch: [Point]) -> Double? {
        var distance = 0.0
        var duration = 0.0
        for (a, b) in zip(stretch, stretch.dropFirst()) {
            distance += a.distance(to: b)
            duration += b.timestamp.timeIntervalSince(a.timestamp)
        }
        return duration > 0 ? distance / duration : nil
    }

    /// The speed band (`TrackexRoute.band(for:)`) of an edge's speed (distance over time, else the end point's
    /// reported speed); nil when neither is known.
    static func speedBand(from a: Point, to b: Point) -> SpeedBand? {
        let seconds = b.timestamp.timeIntervalSince(a.timestamp)
        let speed: Double? = seconds > 0 ? a.distance(to: b) / seconds : DisplayedPoints.plausibleSpeed(of: b)
        return TrackexRoute.band(for: speed)
    }
}

/// Min-heap of stretches by (duration, original order).
private struct StretchHeap {
    struct Item {
        let seconds: TimeInterval
        let node: Int
        let version: Int
    }

    private var items: [Item] = []

    private static func before(_ a: Item, _ b: Item) -> Bool {
        a.seconds != b.seconds ? a.seconds < b.seconds : a.node < b.node
    }

    mutating func push(_ item: Item) {
        items.append(item)
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard Self.before(items[child], items[parent]) else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Item? {
        guard let top = items.first else { return nil }
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var parent = 0
            while true {
                var best = parent
                for child in [2 * parent + 1, 2 * parent + 2]
                where child < items.count && Self.before(items[child], items[best]) { best = child }
                if best == parent { break }
                items.swapAt(best, parent)
                parent = best
            }
        }
        return top
    }
}

/// Fits coordinates into a rectangle on the equirectangular plane around the bounds' centre.
public struct DayRouteProjection: GlowProjection {
    private let centre: Coordinate
    private let metresPerDegreeLon: Double
    private let scale: Double
    private let midX: Double
    private let midY: Double

    private static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

    /// Nil when there is nothing to fit. A route of one place still gets a finite scale.
    public init?(fitting coordinates: [Coordinate], in size: CGSize, inset: CGFloat = 24) {
        guard let first = coordinates.first, size.width > 0, size.height > 0 else { return nil }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for c in coordinates {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        centre = Coordinate(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        metresPerDegreeLon = Self.metresPerDegree * cos(centre.latitude * .pi / 180)
        let widthMetres = (maxLon - minLon) * metresPerDegreeLon
        let heightMetres = (maxLat - minLat) * Self.metresPerDegree
        let availableWidth = max(1, size.width - 2 * inset)
        let availableHeight = max(1, size.height - 2 * inset)
        // At least 50 m across, so a single place is a dot rather than a division by zero.
        let fit = min(availableWidth / max(widthMetres, 50), availableHeight / max(heightMetres, 50))
        scale = Double(fit)
        midX = size.width / 2
        midY = size.height / 2
    }

    public func point(for coordinate: Coordinate) -> CGPoint {
        CGPoint(
            x: midX + (coordinate.longitude - centre.longitude) * metresPerDegreeLon * scale,
            y: midY - (coordinate.latitude - centre.latitude) * Self.metresPerDegree * scale)
    }

    public func unitsPerMetre(at coordinate: Coordinate) -> CGFloat { CGFloat(scale) }
}
