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

    private func gaps(_ c: Coordinate) -> [Double] {
        circles.map { ZoneGeometry.distance(from: $0.centre, to: c) - $0.radiusMetres }
    }

    public func contains(_ coordinate: Coordinate) -> Bool {
        gaps(coordinate).contains { $0 < 0 }
    }

    public func contains(_ point: Point) -> Bool { contains(point.coordinate) }

    /// Signed distance in metres to the nearest circle rim: positive outside every circle, negative
    /// inside. Inside overlapping circles it is the depth in the deepest circle, a lower bound of the
    /// distance to the edge of the union. Nil for an empty set.
    public func distanceToEdge(_ coordinate: Coordinate) -> Double? {
        let g = gaps(coordinate)
        guard !g.isEmpty else { return nil }
        let inside = g.filter { $0 < 0 }
        return inside.isEmpty ? g.min() : inside.min()
    }

    public func distanceToEdge(_ point: Point) -> Double? { distanceToEdge(point.coordinate) }
}
