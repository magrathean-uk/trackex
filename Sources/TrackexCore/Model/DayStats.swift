import Foundation

/// One day's figures, computed from its full-resolution points with the contract's segment rule
/// (interface 3), so a gap or a break never counts as distance travelled or time moving. The caller
/// passes the day's displayed points (`DisplayedPoints.displayed`); `pointCount` is the count given,
/// so a caller that wants the hub's full count sets it afterwards.
public struct DayStats: Sendable, Hashable {
    public var distanceMetres: Double
    /// Time inside route segments, in seconds.
    public var durationSeconds: Double
    /// Metres per second; nil when no point has a known speed.
    public var maxSpeed: Double?
    /// Distance over duration, metres per second; nil without any duration.
    public var meanSpeed: Double?
    public var pointCount: Int

    public init(points: [Point]) {
        self.init(points: points) { $0.distance(to: $1) }
    }

    /// `distance` is a parameter so tests can count the calls.
    init(points: [Point], distance measure: (Point, Point) -> Double) {
        var distance = 0.0
        var duration = 0.0
        var fastest: Double?
        RouteSegments.walk(points, visit: { point, edge in
            if let edge {
                distance += edge.metres
                duration += point.timestamp.timeIntervalSince(edge.from.timestamp)
            }
            if let speed = DisplayedPoints.plausibleSpeed(of: point), fastest.map({ $0 < speed }) ?? true {
                fastest = speed
            }
        }, distance: measure)
        distanceMetres = distance
        durationSeconds = duration
        maxSpeed = fastest
        meanSpeed = duration > 0 ? distance / duration : nil
        pointCount = points.count
    }
}
