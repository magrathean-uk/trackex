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

    /// The day's lines: each segment of at least two points is cut into stretches whose edges fall
    /// on the same stop of the speed ramp, one line per stretch with the stretch's mean speed, so the
    /// route changes colour along its way (DEC-017: mean speed per line, no per-coordinate speed).
    /// Neighbouring stretches share their boundary point, so the route stays continuous.
    public static func lines(of points: [Point]) -> [TrackLine] {
        segments(of: points).flatMap { segment in
            stretches(of: segment).map { stretch in
                TrackLine(
                    coordinates: stretch.map(\.coordinate), source: stretch[0].source,
                    meanSpeed: DayStats(points: stretch).meanSpeed, visits: 1)
            }
        }
    }

    /// Runs of consecutive edges of one segment on the same speed stop; empty below two points.
    static func stretches(of segment: [Point]) -> [[Point]] {
        guard segment.count >= 2 else { return [] }
        var result: [[Point]] = []
        var current = [segment[0]]
        var currentBand: Int?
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

    /// The nearest of the ramp's stops for an edge's speed (distance over time, else the end
    /// point's reported speed); nil when neither is known.
    static func speedBand(from a: Point, to b: Point) -> Int? {
        let seconds = b.timestamp.timeIntervalSince(a.timestamp)
        let speed: Double? = seconds > 0 ? a.distance(to: b) / seconds : (b.speed >= 0 ? b.speed : nil)
        guard let speed else { return nil }
        return Int((TTRoute.speedPosition(speed) * Double(TTRoute.speedStops.count - 1)).rounded())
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
