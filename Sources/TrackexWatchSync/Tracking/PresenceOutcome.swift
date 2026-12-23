import Foundation

/// How a pending takeover ended, for the `presence_end` line (tools/pilot/README.md).
public enum PresenceOutcome: String, Equatable, Sendable {
    case phoneNearby = "phone_nearby"
    case phoneFar = "phone_far"
    case takeover
    case notMoving = "not_moving"
    /// The wait ran out inside a zone: the takeover waits for the watch to leave it.
    case heldInZone = "held_in_zone"
    case cancelled

    /// The reason `WatchTracker` dispatches a far answer with.
    public static let farReason = "phone_far"

    /// The outcome when the change from `before` to `after` ended a pending takeover, otherwise nil.
    public static func between(_ before: WatchTrackingPolicy, _ after: WatchTrackingPolicy, reason: String) -> PresenceOutcome? {
        guard before.isTakeoverPending, !after.isTakeoverPending else { return nil }
        if reason == farReason, after.isTracking { return .phoneFar }
        if !after.phoneAbsent { return .phoneNearby }
        if after.isTracking { return .takeover }
        if after.heldInZoneSince != nil { return .heldInZone }
        return after.state == .dormant ? .notMoving : .cancelled
    }

    /// An undelivered ping is withdrawn only when nobody needs it: the watch stopped moving or tracking was
    /// stopped. After a takeover its late delivery wakes the phone, whose context then ends tracking, and after
    /// a heartbeat alone its answer still shows whether the phone is near.
    public var withdrawsPing: Bool { self == .notMoving || self == .cancelled }
}
