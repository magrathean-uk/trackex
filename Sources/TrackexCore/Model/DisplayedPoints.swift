import Foundation

/// The displayed points of one local day, as the hub computes them (`hub/src/geo/segments.rs`
/// `displayed`, hub-v1 interface 3 rule 1): a point is hidden when a point of a strictly higher
/// `PointSource.priority` (a smaller number) lies within `Contract.sourceOverlapSeconds` of it,
/// either side, inclusive, compared in whole milliseconds.
public enum DisplayedPoints {
    /// A stored speed above this (metres per second, about 1,200 km/h) is a derivation error, not a
    /// measurement. Day figures and the speed chart treat it as unknown, and a step between two points that needs
    /// a higher speed ends its segment (`RouteSegments.isJump`). The hub applies the same number.
    public static let maxPlausibleSpeed: Double = 340

    /// The points that are shown, in the order given. `points` is one day's points; hidden points stay
    /// in the day's detail and its point count, but never in its route, distance or speeds.
    public static func displayed(_ points: [Point]) -> [Point] {
        let window = Int64((Contract.sourceOverlapSeconds * 1000).rounded())
        var timesByPriority: [Int: [Int64]] = [:]
        for point in points {
            timesByPriority[point.source.priority, default: []].append(point.timestamp.epochMilliseconds)
        }
        for key in timesByPriority.keys { timesByPriority[key]?.sort() }
        // Only priorities that exist, best first.
        let ranked = timesByPriority.keys.sorted().map { (priority: $0, times: timesByPriority[$0] ?? []) }
        return points.filter { point in
            let priority = point.source.priority
            let time = point.timestamp.epochMilliseconds
            for entry in ranked where entry.priority < priority {
                if hasTime(in: entry.times, from: time - window, through: time + window) { return false }
            }
            return true
        }
    }

    /// The point's speed in metres per second, or nil when it is unknown (negative) or implausible.
    public static func plausibleSpeed(of point: Point) -> Double? {
        let speed = point.speed
        return speed >= 0 && speed <= maxPlausibleSpeed ? speed : nil
    }

    /// True when sorted `times` holds a value in `lower...upper`.
    private static func hasTime(in times: [Int64], from lower: Int64, through upper: Int64) -> Bool {
        var low = 0
        var high = times.count
        while low < high {
            let mid = (low + high) / 2
            if times[mid] < lower { low = mid + 1 } else { high = mid }
        }
        return low < times.count && times[low] <= upper
    }
}
