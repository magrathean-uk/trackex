import Foundation

/// The limits of `WatchTrackingPolicy` and the questions the app asks it without changing it.
extension WatchTrackingPolicy {
    /// How long a pending takeover waits for the phone to answer the presence ping.
    public static let presenceWait: TimeInterval = 30
    /// A movement signal at most this old counts as moving.
    public static let movementWindow: TimeInterval = 120
    /// Full tracking ends after this long without movement.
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

    public var locationDemand: LocationDemand {
        switch state {
        case .idle, .stopped, .needsReArm: .none
        case .dormant: .dormant
        case .full: .full
        case .zoneSleep: .sleeping
        }
    }

    /// A quiet, armed Watch can remain suspended for hours. Only active recording merits a timeout check.
    public var needsRecordingCheck: Bool { locationDemand == .full }

    /// The watch moved and waits for the phone to answer the presence ping.
    public var isTakeoverPending: Bool { pendingTakeoverSince != nil }

    /// Whether the app should count an earlier activity report as movement again: only while dormant,
    /// within `stillAfter` of the report, never for a report from before the stillness rule last ended full
    /// tracking (GPS refuted it), and at most once per `activityRefresh`. While tracking, kept points carry
    /// movement instead.
    public func countsActivity(reportedAt report: Date?, at now: Date) -> Bool {
        guard state == .dormant, let report, now >= report,
              now.timeIntervalSince(report) <= Self.stillAfter else { return false }
        if let stillSince, report <= stillSince { return false }
        if let lastMovement, now >= lastMovement, now.timeIntervalSince(lastMovement) < Self.activityRefresh { return false }
        return true
    }

    public func isPhoneAbsent(at now: Date) -> Bool {
        if elsewhereSince != nil { return true }
        if let answeredNearAt, now >= answeredNearAt, now.timeIntervalSince(answeredNearAt) <= Self.nearAnswerValidity {
            return false
        }
        return isHeartbeatStale(at: now)
    }

    func isHeartbeatStale(at now: Date) -> Bool {
        guard let reference = lastHeartbeat ?? armedAt else { return false }
        let reply = lastHeartbeat != nil && heartbeatWasPingReply == true
        let validity = reply ? min(staleAfter, Self.nearAnswerValidity) : staleAfter
        return now.timeIntervalSince(reference) > validity
    }

    /// The phone publishes a context whenever a ping wakes it, so a heartbeat stamped while the watch waited
    /// for an answer only shows that the phone replied, not that it travels with the watch.
    func isPingReply(_ stamp: Date?) -> Bool {
        guard let stamp, let lastPingAt else { return false }
        let sinceAsked = stamp.timeIntervalSince(lastPingAt)
        return sinceAsked >= -Self.clockSlack && sinceAsked <= Self.presenceWait + Self.clockSlack
    }

    /// Whether an answer to `id` arriving now is matched to the latest ping.
    public func acceptsAnswer(to id: UUID, at now: Date) -> Bool {
        guard let activePing, activePing.id == id else { return false }
        // A watch clock set back after the ping makes its age negative: only a small step back is slack.
        let age = now.timeIntervalSince(activePing.sentAt)
        return age >= -Self.clockSlack && age <= Self.answerWindow
    }

    /// The presence wait has run out at `now`, whether or not its timeout has been handled yet.
    func presenceWaitExpired(at now: Date) -> Bool {
        pendingTakeoverSince.map { now.timeIntervalSince($0) >= Self.presenceWait } ?? false
    }

    /// A zone exit at `now` takes over at the exit fix: the dormant watch is held in the zone, or its presence wait
    /// has run out and only its timeout callback is still to come.
    public func exitTakesOver(at now: Date) -> Bool {
        state == .dormant && (heldInZoneSince != nil || presenceWaitExpired(at: now))
    }

    /// Whether a takeover at a held zone exit still waits on its ping's answer, so no heartbeat ends it.
    func awaitsExitAnswer(at now: Date) -> Bool {
        guard let exitTakeoverPing else { return false }
        return acceptsAnswer(to: exitTakeoverPing, at: now)
    }
}
