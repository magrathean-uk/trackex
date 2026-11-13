import Foundation
import TrackexWatchSync

/// Mechanism A's `needs-re-arm` flag and its notification episode. An episode starts when the first run
/// after a watch restart finds tracking armed and ends when the policy leaves `needsReArm` (the re-arm tap,
/// a switch to B or a stop). Exactly one notification is posted per episode, however often the app is
/// relaunched, or the watch restarted again, before the tap. A post that fails is tried again at the next
/// launch, because the episode has not had its notification yet.
struct ReArmEpisode: Codable, Hashable {
    /// The `needs-re-arm` flag: set on the first run after a restart, cleared when the episode ends.
    private(set) var needsReArm = false
    /// The episode's notification reached the notification centre.
    private(set) var notified = false

    /// Whether the episode still owes its one notification.
    var owesNotification: Bool { needsReArm && !notified }

    /// The policy entered `needsReArm` (it asked for the re-arm notification).
    mutating func begin() {
        needsReArm = true
    }

    /// The notification was posted; no other one follows in this episode.
    mutating func markNotified() {
        guard needsReArm else { return }
        notified = true
    }

    /// The policy state after an event: the episode ends once the watch no longer waits for a re-arm.
    mutating func follow(_ state: WatchState) {
        guard needsReArm, state != .needsReArm else { return }
        needsReArm = false
        notified = false
    }
}

/// Mechanism B's nudge: once per suspected absence and never while the phone heartbeat is fresh. An absence
/// is identified by the last heartbeat seen before it, so a relaunch or a repeated evaluation during the
/// same absence does not nudge again; a fresh heartbeat followed by a new absence nudges once more.
struct NudgeGate: Codable, Hashable {
    /// The last heartbeat before the absence that was nudged.
    private(set) var nudgedAfterHeartbeat: Date?

    /// True when the nudge may fire now; records the absence when it does.
    mutating func allow(_ policy: WatchTrackingPolicy, at now: Date) -> Bool {
        guard policy.mode == .b, policy.isPhoneAbsent(at: now), let last = policy.lastHeartbeat else { return false }
        guard nudgedAfterHeartbeat != last else { return false }
        nudgedAfterHeartbeat = last
        return true
    }
}
