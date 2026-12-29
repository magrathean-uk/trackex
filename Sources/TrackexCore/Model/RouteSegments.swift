import Foundation

/// The one rule that cuts a day's points into route segments; the day map, its figures and the GPX
/// export all use it.
public enum RouteSegments {
    /// A visit point (`arrived` or `left`): a stop marker that ends a run and is never part of one. The pending
    /// route on the map applies the same rule.
    public static func isVisitMarker(_ point: Point) -> Bool { point.event != nil }

    /// Whether `later` lies further from `earlier`, the displayed point before it, than
    /// `DisplayedPoints.maxPlausibleSpeed` could cover in the time between them: one of the two is a stray fix, so
    /// the edge is neither drawn nor counted. The time counts as at least one second, because two fixes a moment
    /// apart differ by their accuracy, not by travel. The hub applies the same rule (`geo::segments::is_jump`).
    private static func isJump(metres: Double, from earlier: Point, to later: Point) -> Bool {
        let milliseconds = max(later.timestamp.epochMilliseconds - earlier.timestamp.epochMilliseconds, 1000)
        return metres > DisplayedPoints.maxPlausibleSpeed * (Double(milliseconds) / 1000)
    }

    /// Splits time-ordered points by interface 3: before a `breakBefore` point, at a visit point,
    /// where consecutive points are more than `Contract.segmentGapSeconds` apart, at a source switch and at a
    /// position jump (`isJump`). A visit point (`arrived` or `left`) is a stop marker and never joins a segment: iOS
    /// places it at its estimate of the place, which can lie hundreds of metres off the route.
    public static func split(_ points: [Point]) -> [[Point]] {
        var result: [[Point]] = []
        walk(points) { point, edge in
            if edge == nil {
                result.append([point])
            } else {
                result[result.count - 1].append(point)
            }
        }
        return result
    }

    /// The traversal behind `split`, so `DayStats` adds up the same edges without measuring them again. `visit` gets
    /// every point of every segment in time order, with the edge that joins it to the one before and that edge's
    /// length, or nil when the point starts a segment. `distance` is asked once, and only for an edge that no break,
    /// gap or source switch has already cut.
    static func walk(
        _ points: [Point],
        visit: (_ point: Point, _ edge: (from: Point, metres: Double)?) -> Void,
        distance: (Point, Point) -> Double = { $0.distance(to: $1) }
    ) {
        var last: Point?
        for point in points.sorted(by: { $0.timestamp < $1.timestamp }) {
            if isVisitMarker(point) {
                last = nil
                continue
            }
            var edge: (from: Point, metres: Double)?
            if let last, !point.breakBefore,
               !Contract.exceedsSegmentGap(from: last.timestamp, to: point.timestamp), point.source == last.source {
                let metres = distance(last, point)
                if !isJump(metres: metres, from: last, to: point) { edge = (last, metres) }
            }
            visit(point, edge)
            last = point
        }
    }
}
