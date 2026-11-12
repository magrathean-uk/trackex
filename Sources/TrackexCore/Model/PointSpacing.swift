import Foundation

/// Keeps a point only when it is at least 25 m and 5 s after the last kept point and its horizontal
/// accuracy is 50 m or better. An unknown accuracy (negative) is not "50 m or better" and is dropped.
/// A dropped point never moves the reference, so slow drift still produces a point once it adds up.
public struct PointSpacing: Sendable, Hashable {
    public static let minimumDistanceMetres: Double = 25
    public static let minimumIntervalSeconds: TimeInterval = 5
    public static let maximumAccuracyMetres: Double = 50

    /// The last point kept, or nil before the first.
    public private(set) var lastKept: Point?

    public init(lastKept: Point? = nil) { self.lastKept = lastKept }

    /// True and remembered when `point` is kept.
    public mutating func accept(_ point: Point) -> Bool {
        guard point.horizontalAccuracy >= 0, point.horizontalAccuracy <= Self.maximumAccuracyMetres else { return false }
        if let last = lastKept {
            let milliseconds = point.timestamp.epochMilliseconds - last.timestamp.epochMilliseconds
            guard Double(milliseconds) / 1000 >= Self.minimumIntervalSeconds,
                  point.distance(to: last) >= Self.minimumDistanceMetres
            else { return false }
        }
        lastKept = point
        return true
    }

    public mutating func reset() { lastKept = nil }

    /// The kept subset of `points`, in order, starting from this state.
    public mutating func filter(_ points: [Point]) -> [Point] {
        points.filter { accept($0) }
    }
}
