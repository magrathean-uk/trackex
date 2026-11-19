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
    /// A near answer makes the phone count as present for this long from its arrival (it is not a heartbeat).
    public static let nearAnswerValidity: TimeInterval = 60
    /// How far the phone's clock and the watch's may disagree when a heartbeat is matched to a ping.
    static let clockSlack: TimeInterval = 5
    /// While the phone is absent, a watch fix this far from the previous distance signal counts as movement.
    public static let distanceSignalMetres: Double = 150
    /// A watch fix with a known accuracy at most this large can give the distance signal.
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

    /// The delivery mark after `id` reached the phone: only a delivery of the latest ping during its wait while
    /// dormant counts, and it marks that ping when the watch was near the phone's place, otherwise nothing.
    func deliveryMark(for id: UUID, near: Bool, at now: Date) -> UUID? {
        guard isTakeoverPending, state == .dormant, acceptsAnswer(to: id, at: now) else { return deliveredNearPingID }
        return near ? id : nil
    }

    /// Whether an answer to `id` arriving now is matched to the latest ping.
    public func acceptsAnswer(to id: UUID, at now: Date) -> Bool {
        guard mode == .a, let activePing, activePing.id == id else { return false }
        return now.timeIntervalSince(activePing.sentAt) <= Self.answerWindow
    }
}
