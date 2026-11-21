import Foundation

/// The one rule that cuts a day's points into route segments; the day map, its figures and the GPX
/// export all use it.
public enum RouteSegments {
    /// Splits time-ordered points by interface 3: before a `breakBefore` point, after an `arrived`
    /// point, where consecutive points are more than `Contract.segmentGapSeconds` apart, and at a
    /// source switch.
    public static func split(_ points: [Point]) -> [[Point]] {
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
}
