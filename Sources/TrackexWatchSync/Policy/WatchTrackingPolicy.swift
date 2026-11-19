import Foundation

/// The watch's tracking decisions for mechanisms A and B as a pure state machine. The app feeds it
/// events with the current time, persists it between launches and drives Core Location from
/// `locationDemand`; the returned actions are the one-off side effects.
///
/// - A (zero touch): `arm` starts a dormant session. Movement while the phone counts as absent does not start
///   full tracking at once: the policy asks for one presence ping (`sendPresencePing`, the ping in
///   `activePing`) and waits `presenceWait` seconds. The verdict on the phone's answer decides
///   (`presenceAnswer`): near makes the phone count as present for `nearAnswerValidity` only, far takes over
///   at once. A heartbeat without an answer ends the wait; no answer at all, with the watch still moving,
///   takes over, unless the ping reached the phone near where it was last heard (`presenceDelivered`), which
///   counts as near. At most one ping waits at a time, and pings go out at most once per `pingInterval`. A
///   takeover records its time once (`elsewhereSince`); full tracking then ends on a heartbeat stamped after
///   it or by the stillness rule. The first launch after a watch restart, while armed, enters `needsReArm`
///   and asks for exactly one notification per episode (the episode ends at the re-arm tap); `reArmTapped`
///   returns to dormant.
/// - B (one press): `startPressed` starts full tracking; while not tracking, the phone going absent
///   nudges once per absence; the heartbeat returning stops tracking by itself and flushes.
/// - Both: inside a zone, tracking sleeps its GPS (`zoneSleep`) and wakes on leaving.
///
/// The phone counts as absent when the latest heartbeat is more than `staleAfter` seconds old and no near
/// answer arrived in the last `nearAnswerValidity` seconds, or while the watch tracks after a takeover, until
/// a heartbeat stamped after it. Under A, arming starts the heartbeat clock, so a phone never heard from
/// counts as absent `staleAfter` after arming; before the first heartbeat, and under B, it counts as present.
/// The policy never holds a position.
public struct WatchTrackingPolicy: Sendable, Hashable, Codable {
    public enum Event: Sendable, Hashable {
        /// The phone context's mode and `stale_after_s`.
        case configure(mode: WatchMode, staleAfter: TimeInterval)
        /// A phone heartbeat was observed at the event time.
        case heartbeat
        /// A timer tick: re-evaluates heartbeat staleness.
        case tick
        /// A: the wait for an answer to the presence ping is over (evaluated like a tick).
        case presenceTimeout
        /// A: the queued ping reached the phone; `nearPhonePlace` is `PresenceReach.isNearPhonePlace` then.
        case presenceDelivered(pingID: UUID, nearPhonePlace: Bool)
        /// A qualifying activity or distance signal.
        case moving
        /// A: the phone answered a ping, with the verdict the app took from it (`PresenceAnswer.verdict`).
        /// Matched by the ping id and by the watch's own arrival time, never by the phone's clock.
        case presenceAnswer(pingID: UUID, verdict: PresenceAnswer.Verdict)
        /// A: the motion sensor reports the watch is still; a pending takeover is dropped.
        case stoppedMoving
        /// A point passed the spacing filter during a tracking stretch.
        case keptPoint
        /// A: the user arms tracking (Diagnostics screen).
        case arm
        /// The re-arm notification was tapped.
        case reArmTapped
        /// B: Action button or complication press.
        case startPressed
        /// The user switches tracking off.
        case stopPressed
        case enteredZone
        case leftZone
        /// The app launched; `bootID` identifies the current boot (a change means a restart).
        case launched(bootID: String)
    }

    public enum Action: Sendable, Hashable {
        /// Seal and send the pending points to the phone.
        case flush
        /// A: post the single local re-arm notification.
        case postReArmNotification
        /// B: haptic nudge, the phone seems missing and tracking is off.
        case nudge
        /// A: send `activePing` to the phone (`PresenceReach.Route`); it answers with a `PresenceAnswer` and a
        /// fresh heartbeat once its app runs.
        case sendPresencePing
    }

    /// What the location layer should run for the current state.
    public enum LocationDemand: Sendable, Hashable {
        case none, dormant, full, sleeping
    }

    public private(set) var state: WatchState = .idle
    public private(set) var mode: WatchMode
    public private(set) var staleAfter: TimeInterval
    public private(set) var lastHeartbeat: Date?
    public private(set) var phoneAbsent = false
    public private(set) var insideZone = false
    public private(set) var bootID: String?
    public private(set) var lastMovement: Date?
    /// A: when the presence ping went out; set while the watch waits for the phone to answer.
    public private(set) var pendingTakeoverSince: Date?
    /// A: the latest presence ping, kept until it is answered so its answer can be matched.
    public private(set) var activePing: PresencePing?
    /// A: when the watch took over (a far answer, or no answer in time), recorded once per tracking stretch.
    /// The phone counts as absent until a heartbeat stamped after it; the stretch's end clears it.
    public private(set) var elsewhereSince: Date?
    /// A: the latest ping when WatchConnectivity delivered it while the watch was near the phone's place.
    public private(set) var deliveredNearPingID: UUID?
    /// A: when the latest near answer arrived (by the watch's clock); the phone counts as present for
    /// `nearAnswerValidity` from then.
    public private(set) var answeredNearAt: Date?
    /// True when the last heartbeat was the phone's reply to a ping (decided when it arrived).
    public private(set) var heartbeatWasPingReply: Bool?
    /// A: when the latest presence ping was asked for.
    public private(set) var lastPingAt: Date?
    /// A: when arming started the heartbeat clock (used until the first heartbeat).
    public private(set) var armedAt: Date?
    /// A: when the stillness rule last ended full tracking; an activity report from before it is refuted.
    public private(set) var stillSince: Date?

    public init(mode: WatchMode, staleAfter: TimeInterval) {
        self.mode = mode
        self.staleAfter = staleAfter
    }

    public var locationDemand: LocationDemand {
        switch state {
        case .idle, .stopped, .needsReArm: .none
        case .dormant: .dormant
        case .full: .full
        case .zoneSleep: .sleeping
        }
    }

    /// A: the watch moved and waits for the phone to answer the presence ping.
    public var isTakeoverPending: Bool { pendingTakeoverSince != nil }

    public func isPhoneAbsent(at now: Date) -> Bool {
        if elsewhereSince != nil { return true }
        if let answeredNearAt, now >= answeredNearAt, now.timeIntervalSince(answeredNearAt) <= Self.nearAnswerValidity {
            return false
        }
        return isHeartbeatStale(at: now)
    }

    /// A: the watch tracks after a takeover while the phone is in touch again, though not heard from since the
    /// takeover (for example after it answered from far away). The caption says the phone is elsewhere.
    public func isPhoneElsewhere(at now: Date) -> Bool {
        isTracking && elsewhereSince != nil && !isHeartbeatStale(at: now)
    }

    private func isHeartbeatStale(at now: Date) -> Bool {
        guard let reference = lastHeartbeat ?? (mode == .a ? armedAt : nil) else { return false }
        let reply = lastHeartbeat != nil && heartbeatWasPingReply == true
        let validity = reply ? min(staleAfter, Self.nearAnswerValidity) : staleAfter
        return now.timeIntervalSince(reference) > validity
    }

    /// The phone publishes a context whenever a ping wakes it, so a heartbeat stamped while the watch waited
    /// for an answer only shows that the phone replied, not that it travels with the watch.
    func isPingReply(_ stamp: Date?) -> Bool {
        guard mode == .a, let stamp, let lastPingAt else { return false }
        let sinceAsked = stamp.timeIntervalSince(lastPingAt)
        return sinceAsked >= -Self.clockSlack && sinceAsked <= Self.presenceWait + Self.clockSlack
    }

    private var isTracking: Bool { state == .full || state == .zoneSleep }
    private var trackingState: WatchState { insideZone ? .zoneSleep : .full }

    public mutating func handle(_ event: Event, at now: Date) -> [Action] {
        let wasTracking = isTracking
        var actions: [Action] = []
        switch event {
        case let .configure(newMode, newStaleAfter):
            configure(mode: newMode, staleAfter: newStaleAfter)
        case .heartbeat:
            heard(at: now)
        case .tick, .presenceTimeout:
            break
        case .moving, .keptPoint:
            noteMovement(event, at: now)
        case let .presenceAnswer(pingID, verdict):
            answered(pingID, verdict: verdict, at: now)
        case let .presenceDelivered(pingID, near):
            deliveredNearPingID = deliveryMark(for: pingID, near: near, at: now)
        case .stoppedMoving:
            noteStill()
        case .arm, .reArmTapped, .startPressed, .stopPressed:
            actions = userAction(event, at: now)
        case .enteredZone, .leftZone:
            noteMovement(event, at: now)
            setInsideZone(event == .enteredZone)
        case let .launched(newBootID):
            actions = launched(bootID: newBootID, at: now)
        }
        actions += evaluatePresence(at: now)
        actions += evaluateMotion(at: now)
        forgetStretch(wasTracking: wasTracking)
        return actions
    }

    /// Nothing from a tracking stretch outlives it: the takeover mark goes, and the ping that led to it, so its
    /// late answer is no longer matched.
    private mutating func forgetStretch(wasTracking: Bool) {
        guard !isTracking else { return }
        elsewhereSince = nil
        guard wasTracking else { return }
        activePing = nil
        answeredNearAt = nil
    }

    /// A: a moving signal, a kept point while tracking, or leaving a zone (a long zone sleep must not end
    /// in the stillness rule) counts as movement.
    private mutating func noteMovement(_ event: Event, at now: Date) {
        guard mode == .a else { return }
        switch event {
        case .moving, .leftZone: lastMovement = now
        case .keptPoint where isTracking: lastMovement = now
        default: break
        }
    }

    /// A: the watch is still while dormant. Movement is forgotten, so a pending takeover does not happen
    /// and no new ping is asked for until the watch moves again. Full tracking keeps its own stillness rule.
    private mutating func noteStill() {
        guard mode == .a, state == .dormant else { return }
        lastMovement = nil
        pendingTakeoverSince = nil
    }

    private mutating func evaluateMotion(at now: Date) -> [Action] {
        // A pending takeover lives only while A is dormant; a fresh heartbeat or an answer ends it.
        if mode != .a || state != .dormant { pendingTakeoverSince = nil }
        guard mode == .a, phoneAbsent || isTakeoverPending else { return [] }
        if state == .full, lastMovement == nil { lastMovement = now }
        guard let lastMovement, now >= lastMovement else { return [] }
        let elapsed = now.timeIntervalSince(lastMovement)
        if state == .dormant { return evaluateTakeover(moving: elapsed <= Self.movementWindow, at: now) }
        if state == .full, elapsed >= Self.stillAfter {
            state = .dormant
            stillSince = now
            return [.flush]
        }
        return []
    }

    private mutating func userAction(_ event: Event, at now: Date) -> [Action] {
        switch event {
        case .arm:
            if mode == .a, !isTracking { rearm(at: now) }
        case .reArmTapped:
            if mode == .a, state == .needsReArm { rearm(at: now) }
        case .startPressed:
            if !isTracking { state = trackingState }
        case .stopPressed:
            forgetPresence()
            defer { state = .stopped }
            return isTracking ? [.flush] : []
        default:
            break
        }
        return []
    }

    private mutating func configure(mode newMode: WatchMode, staleAfter newStaleAfter: TimeInterval) {
        staleAfter = newStaleAfter
        guard newMode != mode else { return }
        mode = newMode
        forgetPresence()
        // B has no dormant session and no re-arm episode; A starts unarmed.
        if newMode == .b, state == .dormant || state == .needsReArm { state = .idle }
    }

    private mutating func setInsideZone(_ inside: Bool) {
        insideZone = inside
        if inside, state == .full { state = .zoneSleep }
        if !inside, state == .zoneSleep { state = .full }
    }

    private mutating func launched(bootID newBootID: String, at now: Date) -> [Action] {
        // A state armed under A by a build without the arming clock: the clock starts at this launch.
        if mode == .a, armedAt == nil, lastHeartbeat == nil, state == .dormant || isTracking { armedAt = now }
        let restarted = bootID != nil && bootID != newBootID
        bootID = newBootID
        return restarted ? afterRestart() : []
    }

    /// Back to the dormant session; presence is evaluated afresh so a phone already absent starts tracking.
    /// Arming starts the heartbeat clock for a phone never heard from.
    private mutating func rearm(at now: Date) {
        state = .dormant
        phoneAbsent = false
        armedAt = now
        forgetPresence()
    }

    /// Drops the ping, its wait, the takeover mark and the near answer.
    private mutating func forgetPresence() {
        pendingTakeoverSince = nil
        activePing = nil
        deliveredNearPingID = nil
        lastPingAt = nil
        elsewhereSince = nil
        answeredNearAt = nil
    }

    private mutating func afterRestart() -> [Action] {
        switch (mode, state) {
        case (.a, .dormant), (.a, .full), (.a, .zoneSleep):
            state = .needsReArm
            return [.postReArmNotification]
        case (.b, .full), (.b, .zoneSleep):
            state = .idle
            return []
        default:
            // Not armed, already stopped, or already in a re-arm episode: no new notification.
            return []
        }
    }

    private mutating func evaluatePresence(at now: Date) -> [Action] {
        let absent = isPhoneAbsent(at: now)
        guard absent != phoneAbsent else { return [] }
        phoneAbsent = absent
        if absent {
            switch (mode, state) {
            case (.a, .dormant): break
            case (.b, .idle), (.b, .stopped): return [.nudge]
            default: break
            }
            return []
        }
        guard isTracking else { return [] }
        state = mode == .a ? .dormant : .idle
        return [.flush]
    }
}

/// Mechanism A's presence ping, its answer and the activity bound.
extension WatchTrackingPolicy {
    /// Dormant, phone absent: the first movement asks for one presence ping; tracking starts only when
    /// `presenceWait` has passed without an answer or a heartbeat and the watch is still moving.
    private mutating func evaluateTakeover(moving: Bool, at now: Date) -> [Action] {
        guard let since = pendingTakeoverSince else {
            guard moving, phoneAbsent else { return [] }
            return startPing(at: now)
        }
        guard now.timeIntervalSince(since) >= Self.presenceWait else { return [] }
        pendingTakeoverSince = nil
        if let delivered = deliveredNearPingID, delivered == activePing?.id {
            deliveredNearPingID = nil
            answeredNearAt = now
            phoneAbsent = false
            return []
        }
        if moving { takeOver(at: now) }
        return []
    }

    /// One ping at a time, and at most one per `pingInterval`.
    private mutating func startPing(at now: Date) -> [Action] {
        guard pendingTakeoverSince == nil else { return [] }
        if let lastPingAt, now >= lastPingAt, now.timeIntervalSince(lastPingAt) < Self.pingInterval { return [] }
        pendingTakeoverSince = now
        lastPingAt = now
        activePing = PresencePing(sentAt: now)
        deliveredNearPingID = nil
        return [.sendPresencePing]
    }

    /// Full tracking under A, with the takeover time recorded once for the stretch.
    private mutating func takeOver(at now: Date) {
        elsewhereSince = now
        answeredNearAt = nil
        phoneAbsent = true
        state = trackingState
    }

    /// A heartbeat: a ping that waits no longer needs an answer, and a takeover from before the heartbeat's stamp
    /// no longer holds. A stamp from before the takeover leaves the stretch running.
    private mutating func heard(at now: Date) {
        // Decided against the ping that was current when this heartbeat arrived; a later ping must not
        // turn an old reply into an ordinary heartbeat.
        let reply = isPingReply(now)
        lastHeartbeat = now
        heartbeatWasPingReply = reply
        pendingTakeoverSince = nil
        if let elsewhereSince, now > elsewhereSince, !reply { self.elsewhereSince = nil }
    }

    /// The phone answered the latest ping. Near: the phone counts as present for `nearAnswerValidity` (by the
    /// watch's clock), which is not a heartbeat. Far: a dormant watch that is moving takes over at once. While
    /// the watch tracks, an answer changes nothing (the stretch ends on a heartbeat or by stillness). An answer
    /// to an older ping, or one later than `answerWindow`, changes nothing.
    private mutating func answered(_ pingID: UUID, verdict: PresenceAnswer.Verdict, at now: Date) {
        guard acceptsAnswer(to: pingID, at: now) else { return }
        activePing = nil
        deliveredNearPingID = nil
        guard !isTracking else { return }
        pendingTakeoverSince = nil
        guard verdict == .far else {
            answeredNearAt = now
            return
        }
        guard state == .dormant, let lastMovement, now >= lastMovement,
              now.timeIntervalSince(lastMovement) <= Self.movementWindow else { return }
        takeOver(at: now)
    }
}
