import Foundation
import TrackexCore

/// One day's figures, computed from its full-resolution points with the contract's segment rule
/// (interface 3), so a gap or a break never counts as distance travelled or time moving.
public struct DayStats: Sendable, Hashable {
    public var distanceMetres: Double
    /// Time inside route segments, in seconds.
    public var durationSeconds: Double
    /// Metres per second; nil when no point has a known speed.
    public var maxSpeed: Double?
    /// Distance over duration, metres per second; nil without any duration.
    public var meanSpeed: Double?
    public var pointCount: Int

    public init(points: [Point]) {
        let segments = DayRoute.segments(of: points)
        var distance = 0.0
        var duration = 0.0
        for segment in segments {
            for (a, b) in zip(segment, segment.dropFirst()) {
                distance += a.distance(to: b)
                duration += b.timestamp.timeIntervalSince(a.timestamp)
            }
        }
        distanceMetres = distance
        durationSeconds = duration
        maxSpeed = points.lazy.map(\.speed).filter { $0 >= 0 }.max()
        meanSpeed = duration > 0 ? distance / duration : nil
        pointCount = points.count
    }
}

/// Route segments of a day's points and the lines the glow renderer draws.
public enum DayRoute {
    /// Splits time-ordered points by interface 3: before a `breakBefore` point, after an `arrived`
    /// point, where consecutive points are more than `Contract.segmentGapSeconds` apart, and at a
    /// source switch.
    public static func segments(of points: [Point]) -> [[Point]] {
        var result: [[Point]] = []
        var current: [Point] = []
        for point in points.sorted(by: { $0.timestamp < $1.timestamp }) {
            if let last = current.last {
                let splits = point.breakBefore
                    || last.event == .arrived
                    || point.timestamp.timeIntervalSince(last.timestamp) > Contract.segmentGapSeconds
                    || point.source != last.source
                if splits {
                    result.append(current)
                    current = []
                }
            }
            current.append(point)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// One line per segment of at least two points, with the segment's mean speed.
    public static func lines(of points: [Point]) -> [TrackLine] {
        segments(of: points).compactMap { segment in
            guard segment.count >= 2 else { return nil }
            let stats = DayStats(points: segment)
            return TrackLine(
                coordinates: segment.map(\.coordinate), source: segment[0].source,
                meanSpeed: stats.meanSpeed, visits: 1)
        }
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
