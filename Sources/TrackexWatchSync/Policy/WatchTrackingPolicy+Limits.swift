import Foundation

/// The limits of `WatchTrackingPolicy` and the questions the app asks it without changing it.
extension WatchTrackingPolicy {
    /// How long a pending takeover waits for the phone to answer the presence ping.
    public static let presenceWait: TimeInterval = 30
    /// A movement signal at most this old counts as moving.
    public static let movementWindow: TimeInterval = 120
    /// Full tracking under A ends after this long without movement.
    public static let stillAfter: TimeInterval = 600
    /// An answer counts only this long after its ping was asked for (by the watch's clock).
    public static let answerWindow: TimeInterval = 600
    /// An earlier activity report counts as movement again at most this often.
    public static let activityRefresh: TimeInterval = 60
    /// Presence pings go out at most this often.
    public static let pingInterval: TimeInterval = 60
    /// A dormant fix this far plus its own accuracy from `presenceAnchor` asks the phone again.
    public static let awayMetres: Double = 150
    /// A watch fix with a known accuracy at most this large can anchor presence or start a ping.
    public static let usableAccuracy: Double = 65

    /// Whether the app should count an earlier activity report as movement again: only under A while dormant,
    /// within `stillAfter` of the report, never for a report from before the stillness rule last ended full
    /// tracking (GPS refuted it), and at most once per `activityRefresh`. While tracking, kept points carry
    /// movement instead.
    public func countsActivity(reportedAt report: Date?, at now: Date) -> Bool {
        guard mode == .a, state == .dormant, let report, now >= report,
              now.timeIntervalSince(report) <= Self.stillAfter else { return false }
        if let stillSince, report <= stillSince { return false }
        if let lastMovement, now >= lastMovement, now.timeIntervalSince(lastMovement) < Self.activityRefresh { return false }
        return true
    }

    /// Whether an answer to `id` arriving now is matched to the latest ping.
    public func acceptsAnswer(to id: UUID, at now: Date) -> Bool {
        guard mode == .a, let activePing, activePing.id == id else { return false }
        return now.timeIntervalSince(activePing.sentAt) <= Self.answerWindow
    }

    /// A watch fix that can anchor presence or start a ping: a known accuracy of `usableAccuracy` or better.
    static func isUsable(watch fix: PresenceAnswer.Fix?) -> Bool {
        guard let fix else { return false }
        return fix.isUsable && fix.horizontalAccuracy <= usableAccuracy
    }
}
