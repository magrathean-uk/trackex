import Foundation

/// The `needs-re-arm` flag and its notification episode. An episode starts when the first run
/// after a watch restart finds tracking armed and ends when the policy leaves `needsReArm` (the re-arm tap
/// or a stop). Exactly one notification is posted per episode, however often the app is
/// relaunched, or the watch restarted again, before the tap. A post that fails is tried again at the next
/// launch, because the episode has not had its notification yet.
public struct ReArmEpisode: Codable, Hashable, Sendable {
    /// The `needs-re-arm` flag: set on the first run after a restart, cleared when the episode ends.
    private(set) var needsReArm = false
    /// The episode's notification reached the notification centre.
    private(set) var notified = false

    /// Stable across later boots until this specific episode ends.
    public private(set) var notificationID: String?

    public init() {}

    /// Whether the episode still owes its one notification.
    public var owesNotification: Bool { needsReArm && !notified }

    /// The policy entered `needsReArm` (it asked for the re-arm notification).
    public mutating func begin() {
        if notificationID == nil {
            notificationID = UUID().uuidString
            // A pre-upgrade episode can already have delivered its alert without an ID.
            if !needsReArm { notified = false }
        }
        needsReArm = true
    }

    /// The notification was posted; no other one follows in this episode.
    public mutating func markNotified() {
        guard needsReArm else { return }
        notified = true
    }

    /// The policy state after an event: the episode ends once the watch no longer waits for a re-arm.
    public mutating func follow(_ state: WatchState) {
        guard needsReArm, state != .needsReArm else { return }
        needsReArm = false
        notificationID = nil
        notified = false
    }
}
