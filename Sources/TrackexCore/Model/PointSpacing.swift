import Foundation

/// Keeps a point only when it is at least 25 m and 5 s after the last kept point and its horizontal
/// accuracy is 50 m or better. An unknown accuracy (negative) is not "50 m or better" and is dropped.
/// A dropped point never moves the reference, so slow drift still produces a point once it adds up.
///
/// The watch also keeps a held point (`keep(_:holdAfter:)`): an accurate point at least `holdAfter` seconds after
/// the last kept one, however close. Without it a stop of a few minutes on a walk leaves the moving points either
/// side of it more than 60 s apart (build 11 walk: 182 s for 25 m), which reads as a gap in the route.
public struct PointSpacing: Sendable, Hashable {
    public static let minimumDistanceMetres: Double = 25
    public static let minimumIntervalSeconds: TimeInterval = 5
    public static let maximumAccuracyMetres: Double = 50
    /// The watch's `holdAfter` in full tracking: below the 60 s gap bar with a fix a second to spare.
    public static let watchHoldSeconds: TimeInterval = 50

    /// Why a point was kept.
    public enum Keep: Sendable, Hashable {
        /// At least 25 m and 5 s from the last kept point: the device moved.
        case spaced
        /// Closer than 25 m but `holdAfter` seconds after the last kept point: the device stayed about put.
        case held
    }

    /// The last point kept, or nil before the first.
    public private(set) var lastKept: Point?

    public init(lastKept: Point? = nil) { self.lastKept = lastKept }

    /// True and remembered when `point` is kept.
    public mutating func accept(_ point: Point) -> Bool {
        keep(point, holdAfter: nil) != nil
    }

    /// How `point` is kept (and remembered), or nil when it is dropped. With `holdAfter`, an accurate point at
    /// least that many seconds after the last kept one is kept as `.held` even when it is closer than 25 m.
    public mutating func keep(_ point: Point, holdAfter: TimeInterval?) -> Keep? {
        guard point.horizontalAccuracy >= 0, point.horizontalAccuracy <= Self.maximumAccuracyMetres else { return nil }
        var kind = Keep.spaced
        if let last = lastKept {
            // Seconds from Date, not epoch milliseconds: Int is 32 bits on the watch (arm64_32).
            let seconds = point.timestamp.timeIntervalSince(last.timestamp)
            guard seconds >= Self.minimumIntervalSeconds else { return nil }
            if point.distance(to: last) < Self.minimumDistanceMetres {
                guard let holdAfter, seconds >= holdAfter else { return nil }
                kind = .held
            }
        }
        lastKept = point
        return kind
    }

    public mutating func reset() { lastKept = nil }

    /// The kept subset of `points`, in order, starting from this state.
    public mutating func filter(_ points: [Point]) -> [Point] {
        points.filter { accept($0) }
    }
}
