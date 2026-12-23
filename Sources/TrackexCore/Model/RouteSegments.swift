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
    static func isJump(from earlier: Point, to later: Point) -> Bool {
        let milliseconds = max(later.timestamp.epochMilliseconds - earlier.timestamp.epochMilliseconds, 1000)
        return earlier.distance(to: later) > DisplayedPoints.maxPlausibleSpeed * (Double(milliseconds) / 1000)
    }

    /// Splits time-ordered points by interface 3: before a `breakBefore` point, at a visit point,
    /// where consecutive points are more than `Contract.segmentGapSeconds` apart, at a source switch and at a
    /// position jump (`isJump`). A visit point (`arrived` or `left`) is a stop marker and never joins a segment: iOS
    /// places it at its estimate of the place, which can lie hundreds of metres off the route.
    public static func split(_ points: [Point]) -> [[Point]] {
        var result: [[Point]] = []
        var current: [Point] = []
        for point in points.sorted(by: { $0.timestamp < $1.timestamp }) {
            if isVisitMarker(point) {
                if !current.isEmpty { result.append(current) }
                current = []
                continue
            }
            if let last = current.last {
                let splits = point.breakBefore
                    || Contract.exceedsSegmentGap(from: last.timestamp, to: point.timestamp)
                    || point.source != last.source
                    || isJump(from: last, to: point)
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
}
