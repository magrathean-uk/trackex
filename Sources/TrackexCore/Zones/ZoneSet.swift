import Foundation

/// A set of possibly overlapping zone circles. A point is inside when its gap to any circle is
/// negative; a point exactly on a rim is outside. Distances are measured in `ZoneGeometry`'s plane, longitude the
/// short way round (docs/api/hub-v1.md, geometry definitions).
public struct ZoneSet: Sendable, Hashable {
    public static let defaultRadiusMetres: Double = 150

    public let circles: [ZoneCircle]

    /// Radii outside 10 to 5000 m are clamped into range, so a bad value never silently drops a zone.
    public init(circles: [ZoneCircle]) {
        let range = Contract.circleRadiusRange
        self.circles = circles.map {
            var c = $0
            c.radiusMetres = c.radiusMetres.isFinite
                ? min(max(c.radiusMetres, range.lowerBound), range.upperBound)
                : Self.defaultRadiusMetres
            return c
        }
    }

    public var isEmpty: Bool { circles.isEmpty }

    public func contains(_ coordinate: Coordinate) -> Bool {
        contains(coordinate, distance: ZoneGeometry.distance(from:to:))
    }

    /// Stops at the first circle that holds the coordinate. `distance` is a parameter so tests can count the calls.
    func contains(_ coordinate: Coordinate, distance: (Coordinate, Coordinate) -> Double) -> Bool {
        circles.contains { distance($0.centre, coordinate) - $0.radiusMetres < 0 }
    }

    public func contains(_ point: Point) -> Bool { contains(point.coordinate) }

    /// Every circle that holds the coordinate, in set order, from one pass. Empty exactly when `contains` is false.
    public func members(containing coordinate: Coordinate) -> [ZoneCircle] {
        members(containing: coordinate, distance: ZoneGeometry.distance(from:to:))
    }

    /// `distance` is a parameter so tests can count the calls.
    func members(containing coordinate: Coordinate, distance: (Coordinate, Coordinate) -> Double) -> [ZoneCircle] {
        circles.filter { distance($0.centre, coordinate) - $0.radiusMetres < 0 }
    }

    /// Signed distance in metres to the nearest circle rim: positive outside every circle, negative
    /// inside. Inside overlapping circles it is the depth in the deepest circle, a lower bound of the
    /// distance to the edge of the union. Nil for an empty set.
    public func distanceToEdge(_ coordinate: Coordinate) -> Double? {
        var nearest: Double?
        var deepest: Double?
        for circle in circles {
            let gap = ZoneGeometry.distance(from: circle.centre, to: coordinate) - circle.radiusMetres
            // A negative gap wins over `nearest`, which stays NaN when the first circle's centre is malformed.
            if gap < 0, deepest.map({ gap < $0 }) ?? true { deepest = gap }
            if nearest.map({ gap < $0 }) ?? true { nearest = gap }
        }
        return deepest ?? nearest
    }

    public func distanceToEdge(_ point: Point) -> Double? { distanceToEdge(point.coordinate) }
}
