import Foundation

/// Cuts polylines at circles in the equirectangular projection around each circle's centre, longitude and
/// edges taken the short way round (`ZoneGeometry`, hub-v1 geometry definitions): inside is a gap below zero,
/// so a point on the rim is outside.
public enum CircleClip {
    /// The parts of `line` outside every circle, each with at least two coordinates. A cut adds the
    /// rim point where the line leaves or enters a circle.
    public static func outside(_ line: [Coordinate], circles: [ZoneCircle]) -> [[Coordinate]] {
        circles.reduce([line]) { pieces, circle in pieces.flatMap { outside($0, circle: circle) } }
    }

    public static func outside(_ line: [Coordinate], circle: ZoneCircle) -> [[Coordinate]] {
        guard let first = line.first else { return [] }
        let projection = Projection(circle: circle)
        var pieces: [[Coordinate]] = []
        var current: [Coordinate] = projection.isInside(first) ? [] : [first]
        func flush() {
            if current.count >= 2 { pieces.append(current) }
            current = []
        }
        for (a, b) in zip(line, line.dropFirst()) {
            if let (enter, leave) = projection.insideInterval(from: a, to: b) {
                if enter > 0 { current.append(projection.point(at: enter, from: a, to: b)) }
                flush()
                if leave < 1 {
                    current = [projection.point(at: leave, from: a, to: b), b]
                } else if !projection.isInside(b) {
                    current = [b]
                }
            } else {
                current.append(b)
            }
        }
        flush()
        return pieces
    }

    /// Whether the straight edge from `a` to `b` passes inside the circle.
    public static func crosses(from a: Coordinate, to b: Coordinate, circle: ZoneCircle) -> Bool {
        Projection(circle: circle).insideInterval(from: a, to: b) != nil
    }

    private struct Projection {
        let circle: ZoneCircle

        func isInside(_ c: Coordinate) -> Bool {
            ZoneGeometry.distance(from: circle.centre, to: c) - circle.radiusMetres < 0
        }

        /// The parameter range in (0, 1) where the edge is strictly inside the circle, or nil.
        func insideInterval(from a: Coordinate, to b: Coordinate) -> (enter: Double, leave: Double)? {
            let (p, q) = ZoneGeometry.edge(from: a, to: b, around: circle.centre)
            let dx = q.x - p.x
            let dy = q.y - p.y
            let qa = dx * dx + dy * dy
            let qb = 2 * (p.x * dx + p.y * dy)
            let qc = p.x * p.x + p.y * p.y - circle.radiusMetres * circle.radiusMetres
            if qa == 0 { return qc < 0 ? (0, 1) : nil }
            let discriminant = qb * qb - 4 * qa * qc
            guard discriminant > 0 else { return nil }
            let root = discriminant.squareRoot()
            let enter = max(0, (-qb - root) / (2 * qa))
            let leave = min(1, (-qb + root) / (2 * qa))
            return enter < leave ? (enter, leave) : nil
        }

        func point(at t: Double, from a: Coordinate, to b: Coordinate) -> Coordinate {
            ZoneGeometry.point(at: t, from: a, to: b)
        }
    }
}
