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
    /// The day of the line nearest to `coordinate` within `toleranceMetres`, or nil. A tap inside a
    /// clip circle finds nothing, because nothing is drawn there.
    public static func day(
        at coordinate: Coordinate, toleranceMetres: Double, in days: [DayTrack], clipCircles: [ZoneCircle]
    ) -> LocalDay? {
        guard toleranceMetres > 0,
              !clipCircles.contains(where: { distance(coordinate, $0.centre) < $0.radiusMetres })
        else { return nil }
        var best: (day: LocalDay, metres: Double)?
        for track in days {
            for line in track.lines {
                let metres = distance(from: coordinate, to: line.coordinates)
                if metres <= toleranceMetres, metres < best?.metres ?? .infinity { best = (track.date, metres) }
            }
        }
        return best?.day
    }

    /// Metres from `point` to the nearest part of a polyline, on a local equirectangular plane
    /// around `point` (accurate at tap distances).
    static func distance(from point: Coordinate, to line: [Coordinate]) -> Double {
        guard let first = line.first else { return .infinity }
        let plane = LocalPlane(origin: point)
        var previous = plane.xy(first)
        var nearest = (previous.x * previous.x + previous.y * previous.y).squareRoot()
        for coordinate in line.dropFirst() {
            let next = plane.xy(coordinate)
            nearest = min(nearest, distanceFromOrigin(toSegment: previous, next))
            previous = next
        }
        return nearest
    }

    static func distance(_ a: Coordinate, _ b: Coordinate) -> Double {
        let p = LocalPlane(origin: a).xy(b)
        return (p.x * p.x + p.y * p.y).squareRoot()
    }

    private static func distanceFromOrigin(
        toSegment a: (x: Double, y: Double), _ b: (x: Double, y: Double)
    ) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared > 0 ? min(1, max(0, -(a.x * dx + a.y * dy) / lengthSquared)) : 0
        let x = a.x + t * dx
        let y = a.y + t * dy
        return (x * x + y * y).squareRoot()
    }

    private struct LocalPlane {
        let origin: Coordinate
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

        func xy(_ c: Coordinate) -> (x: Double, y: Double) {
            var dLon = c.longitude - origin.longitude
            if dLon > 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
            return (
                dLon * metresPerDegree * cos(origin.latitude * .pi / 180),
                (c.latitude - origin.latitude) * metresPerDegree)
        }
    }
}
