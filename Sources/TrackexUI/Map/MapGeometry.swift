import Foundation
import TrackexCore

/// Picks the hub's simplification level from the map's zoom.
public enum MapSimplification {
    /// The coarsest level whose tolerance is at most one screen point, so simplification never
    /// moves a line by a visible amount; level 0 when even its tolerance is larger.
    public static func level(metresPerPoint: Double) -> Int {
        guard metresPerPoint.isFinite, metresPerPoint > 0 else { return 0 }
        let tolerances = Contract.simplificationTolerancesMetres
        return tolerances.indices.last { tolerances[$0] <= metresPerPoint } ?? 0
    }

    /// The coarsest level, drawn before the map knows its zoom.
    public static var coarsest: Int { Contract.simplificationTolerancesMetres.count - 1 }
}

/// Finds the day of the line under a tap.
public enum MapHitTest {
    /// Days whose nearest line is within this many metres of the overall nearest count as tied; the
    /// newest of them wins, because repeated trips along one route simplify to slightly different lines.
    /// The slack grows with the tap tolerance (a quarter of it, at least 3 m), because that is how far
    /// the simplified lines of one route drift apart when the map is zoomed out.
    static func tieSlackMetres(toleranceMetres: Double) -> Double { max(3, toleranceMetres * 0.25) }

    /// The day of the line nearest to `coordinate` within `toleranceMetres`, or nil; of days that are
    /// equally near the newest wins. A tap inside a clip circle finds nothing, because nothing is
    /// drawn there.
    public static func day(
        at coordinate: Coordinate, toleranceMetres: Double, in days: [DayTrack], clipCircles: [ZoneCircle]
    ) -> LocalDay? {
        choose(hits(at: coordinate, toleranceMetres: toleranceMetres, in: days, clipCircles: clipCircles),
               toleranceMetres: toleranceMetres)
    }

    /// A day's nearest drawn line to a tap, in metres.
    struct Hit: Equatable {
        var day: LocalDay
        var metres: Double
    }

    /// Each day with a line drawn within `toleranceMetres` of `coordinate`, with its nearest distance. Only the
    /// parts of a line outside every clip circle count (#296): a tap just outside a mask cannot pick a stretch
    /// that is hidden, and a hidden stretch never makes a day nearer. Nothing inside a clip circle, and never an edge
    /// across the antimeridian, which is not drawn (`GlowRenderCore.seamPieces`).
    static func hits(
        at coordinate: Coordinate, toleranceMetres: Double, in days: [DayTrack], clipCircles: [ZoneCircle]
    ) -> [Hit] {
        guard toleranceMetres > 0,
              !clipCircles.contains(where: { distance(coordinate, $0.centre) < $0.radiusMetres })
        else { return [] }
        let plane = LocalPlane(origin: coordinate)
        // Circles on the tap's plane, as far as they can touch a line within the tolerance.
        let masks = clipCircles.compactMap { circle -> SegmentMask? in
            let centre = plane.xy(circle.centre)
            guard (centre.x * centre.x + centre.y * centre.y).squareRoot() < circle.radiusMetres + toleranceMetres + 1
            else { return nil }
            return SegmentMask(x: centre.x, y: centre.y, radius: circle.radiusMetres)
        }
        var found: [Hit] = []
        for track in days {
            var nearest = Double.infinity
            for line in track.lines { nearest = min(nearest, distance(plane: plane, to: line.coordinates, masks: masks)) }
            if nearest <= toleranceMetres { found.append(Hit(day: track.date, metres: nearest)) }
        }
        return found
    }

    /// The day of the nearest hit; of days within the tie slack of it the newest.
    static func choose(_ hits: [Hit], toleranceMetres: Double) -> LocalDay? {
        guard let best = hits.map(\.metres).min() else { return nil }
        let slack = tieSlackMetres(toleranceMetres: toleranceMetres)
        return hits.filter { $0.metres <= best + slack }.map(\.day).max()
    }

    /// Metres from `point` to the nearest part of a polyline, on a local equirectangular plane
    /// around `point` (accurate at tap distances).
    static func distance(from point: Coordinate, to line: [Coordinate]) -> Double {
        distance(plane: LocalPlane(origin: point), to: line, masks: [])
    }

    private static func distance(plane: LocalPlane, to line: [Coordinate], masks: [SegmentMask]) -> Double {
        guard var previous = line.first else { return .infinity }
        if line.count == 1 {
            let only = plane.xy(previous)
            let inside = masks.contains { hypot(only.x - $0.x, only.y - $0.y) < $0.radius }
            return inside ? .infinity : hypot(only.x, only.y)
        }
        var nearest = Double.infinity
        for next in line.dropFirst() {
            defer { previous = next }
            guard !GlowRenderCore.crossesSeam(previous, next) else { continue }
            let (a, b) = plane.edge(previous, next)
            nearest = min(nearest, SegmentMask.distance(from: (0, 0), toSegment: a, b, masks: masks))
        }
        return nearest
    }

    static func distance(_ a: Coordinate, _ b: Coordinate) -> Double {
        let p = LocalPlane(origin: a).xy(b)
        return (p.x * p.x + p.y * p.y).squareRoot()
    }

    private struct LocalPlane {
        let origin: Coordinate
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

        func xy(_ c: Coordinate) -> (x: Double, y: Double) {
            xy(c, turn: fullTurn(c.longitude - origin.longitude))
        }

        /// The ends of a drawn edge, both in the copy of the world where the edge's middle is nearest the origin. Wrapped
        /// one by one, the ends of an edge on the far side of the world would land on either side of the origin.
        func edge(_ a: Coordinate, _ b: Coordinate) -> ((x: Double, y: Double), (x: Double, y: Double)) {
            let turn = fullTurn((a.longitude + b.longitude) / 2 - origin.longitude)
            return (xy(a, turn: turn), xy(b, turn: turn))
        }

        /// The turn, in degrees, that brings a difference in longitude to within half of one.
        private func fullTurn(_ dLon: Double) -> Double { dLon > 180 ? -360 : dLon < -180 ? 360 : 0 }

        private func xy(_ c: Coordinate, turn: Double) -> (x: Double, y: Double) {
            (
                (c.longitude - origin.longitude + turn) * metresPerDegree * cos(origin.latitude * .pi / 180),
                (c.latitude - origin.latitude) * metresPerDegree)
        }
    }
}
