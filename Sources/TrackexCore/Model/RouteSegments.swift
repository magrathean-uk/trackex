import Foundation

/// The one rule that cuts a day's points into route segments; the day map, its figures and the GPX
/// export all use it.
public enum RouteSegments {
    /// A visit point (`arrived` or `left`): a stop marker that ends a run and is never part of one. The pending
    /// route on the map applies the same rule.
    public static func isVisitMarker(_ point: Point) -> Bool { point.event != nil }

    /// Splits time-ordered points by interface 3: before a `breakBefore` point, at a visit point,
    /// where consecutive points are more than `Contract.segmentGapSeconds` apart, and at a source
    /// switch. A visit point (`arrived` or `left`) is a stop marker and never joins a segment: iOS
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
