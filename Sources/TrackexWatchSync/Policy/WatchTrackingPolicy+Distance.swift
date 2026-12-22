import Foundation
import TrackexCore

/// What a fix does to the distance signal: the anchor to keep from now on, and whether the fix counts as moving.
public struct DistanceSignal: Sendable, Hashable {
    public var anchor: Coordinate
    public var moving: Bool
}

extension WatchTrackingPolicy {
    /// The distance signal while the phone is absent. `anchor` is the watch's own position where the phone was last
    /// heard, or of the first fix (nil until then). A fix of `usableAccuracy` or better more than
    /// `distanceSignalMetres` from it counts as moving and becomes the new anchor, so a watch that stays put stops
    /// counting as moving. Nil when the fix changes nothing. `metres` measures between two positions.
    public func distanceSignal(
        anchor: Coordinate?, fix: Coordinate, accuracy: Double, at now: Date, metres: (Coordinate, Coordinate) -> Double
    ) -> DistanceSignal? {
        guard let anchor else { return DistanceSignal(anchor: fix, moving: false) }
        guard isPhoneAbsent(at: now), accuracy >= 0, accuracy <= Self.usableAccuracy,
              metres(anchor, fix) > Self.distanceSignalMetres else { return nil }
        return DistanceSignal(anchor: fix, moving: true)
    }
}
