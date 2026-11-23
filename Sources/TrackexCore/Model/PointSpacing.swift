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
        /// At least 25 m from the last spaced point and 5 s after the last kept one: the device moved.
        case spaced
        /// Closer than 25 m but `holdAfter` seconds after the last kept point: the device stayed about put.
        case held
    }

    /// The last point kept, held or spaced, or nil before the first.
    public private(set) var lastKept: Point?
    /// The last point kept as `.spaced`: the 25 m reference. A held point never moves it, so a slow walk still
    /// gives a spaced point (movement) every 25 m however many points it held in between.
    public private(set) var lastSpaced: Point?

    /// Starts from `lastKept` as both references (the phone pipeline seeds it after a stay marker).
    public init(lastKept: Point? = nil) {
        self.lastKept = lastKept
        lastSpaced = lastKept
    }

    /// True and remembered when `point` is kept.
    public mutating func accept(_ point: Point) -> Bool {
        keep(point, holdAfter: nil) != nil
    }

    /// How `point` is kept (and remembered), or nil when it is dropped. It must be 5 s after the last kept
    /// point. `.spaced` needs 25 m from the last spaced point; with `holdAfter`, an accurate point at least that
    /// many seconds after the last kept one is kept as `.held` even when it is closer.
    public mutating func keep(_ point: Point, holdAfter: TimeInterval?) -> Keep? {
        guard point.horizontalAccuracy >= 0, point.horizontalAccuracy <= Self.maximumAccuracyMetres else { return nil }
        guard let last = lastKept else {
            remember(point, as: .spaced)
            return .spaced
        }
        let seconds = Self.seconds(from: last, to: point)
        guard seconds >= Self.minimumIntervalSeconds else { return nil }
        if point.distance(to: lastSpaced ?? last) >= Self.minimumDistanceMetres {
            remember(point, as: .spaced)
            return .spaced
        }
        guard let holdAfter, seconds >= holdAfter else { return nil }
        remember(point, as: .held)
        return .held
    }

    /// Keeps `point` as the first point of an outing whatever its spacing (the watch's held-exit fix: the caller
    /// has already bounded its accuracy). It becomes both references.
    public mutating func anchor(_ point: Point) -> Keep {
        remember(point, as: .spaced)
        return .spaced
    }

    public mutating func reset() {
        lastKept = nil
        lastSpaced = nil
    }

    private mutating func remember(_ point: Point, as kind: Keep) {
        lastKept = point
        if kind == .spaced { lastSpaced = point }
    }

    /// Seconds between the two points at the wire's millisecond precision, in 64-bit milliseconds (Int is
    /// 32 bits on the watch, arm64_32).
    private static func seconds(from earlier: Point, to later: Point) -> TimeInterval {
        Double(later.timestamp.epochMilliseconds - earlier.timestamp.epochMilliseconds) / 1000
    }

    /// The kept subset of `points`, in order, starting from this state.
    public mutating func filter(_ points: [Point]) -> [Point] {
        points.filter { accept($0) }
    }
}
