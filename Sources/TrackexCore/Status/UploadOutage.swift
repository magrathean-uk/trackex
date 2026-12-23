import Foundation

/// When the owner is told that uploads have failed for a day: points have waited since the hub could first not be
/// reached, and nothing has reached it since. One alert for each outage, as for tracking alerts.
///
/// Kept by the app across launches (`Codable`), because a relaunch in the background starts the outbox's own count
/// again. The alert is a local notification scheduled when the outage starts and cancelled when it ends, so it also
/// comes while the app is suspended and learns nothing new.
public struct UploadOutage: Codable, Equatable, Sendable {
    public static let delay: TimeInterval = 24 * 3600

    /// Since when points have waited for a hub that could not be reached; nil while uploads work.
    public private(set) var since: Date?

    public enum Change: Equatable, Sendable {
        case none
        /// An outage began: post one notification at this time.
        case schedule(Date)
        /// It ended: remove the notification, delivered or not.
        case cancel
    }

    public init() {}

    /// The queue changed or a send ended. `unreachableSince` is the outbox's own record, nil also after a relaunch, so
    /// only a confirmed upload or a queue with nothing waiting ends an outage. `status` nil (the store could not be
    /// read) changes nothing.
    public mutating func note(status: OutboxStatus?, unreachableSince: Date?, now: Date) -> Change {
        guard let status else { return .none }
        let waiting = status.pendingPoints > status.quarantinedPoints
        if let began = since {
            let confirmed = status.lastUploadAt.map { $0 > began } ?? false
            if !waiting || confirmed {
                since = nil
                return .cancel
            }
            // The phone's clock was set back past the start: count from now, or the alert would wait for that time too.
            guard began > now else { return .none }
            since = now
            return .schedule(now.addingTimeInterval(Self.delay))
        }
        guard waiting, let unreachableSince else { return .none }
        let start = min(unreachableSince, now)
        since = start
        return .schedule(start.addingTimeInterval(Self.delay))
    }

    /// Whether the outage has lasted long enough for the Settings badge to count it.
    public func isOverdue(now: Date) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) >= Self.delay
    }
}
