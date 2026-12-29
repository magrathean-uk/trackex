import Foundation

/// The watch's tracking decisions (zero touch: the watch takes over by itself) as a pure state machine. The app feeds it
/// events with the current time, persists it between launches and drives Core Location from
/// `locationDemand`; the returned actions are the one-off side effects.
///
/// - `arm` starts a dormant session. Movement while the phone counts as absent does not start
///   full tracking at once: the policy asks for one presence ping (`sendPresencePing`, the ping in
///   `activePing`) and waits `presenceWait` seconds. The verdict on the phone's answer decides
///   (`presenceAnswer`): near makes the phone count as present for `nearAnswerValidity` only, far takes over
///   at once. A heartbeat without an answer ends the wait; no answer at all, with the watch still moving,
///   takes over. At most one ping waits at a time, and pings go out at most once per `pingInterval`. A
///   takeover records its time once (`elsewhereSince`); full tracking then ends on a heartbeat stamped after
///   it or by the stillness rule. The first launch after a watch restart, while armed, enters `needsReArm`
///   and asks for exactly one notification per episode (the episode ends at the re-arm tap); `reArmTapped`
///   returns to dormant.
/// - Inside a zone, tracking sleeps its GPS (`zoneSleep`) and wakes on leaving.
/// - A wait that runs out without an answer while the watch is inside a zone does not take over
///   (`heldInZoneSince`): nothing is recorded inside a zone anyway, and a phone left asleep there often answers
///   late (the queued ping reaches its app only when iOS next runs it; build 11 had four false outings at home).
///   No further ping goes out while the watch stays in the zone. Leaving the zone takes over at once: the phone
///   already had a whole wait to answer, and a second wait outside would put the first point too far beyond the
///   exit (330 m at 11 m/s). A re-entry after that is zone sleep within the stretch. The stretch waits for the
///   answer to its ping (`exitTakeoverPing`): no heartbeat ends it while that ping can still be answered, since
///   a heartbeat carries no ping id and may be the phone waking for the ping far away; a near answer ends it, and
///   once the ping is answered or its `answerWindow` is over a heartbeat or stillness ends it as usual. A far
///   answer still takes over inside a zone.
/// - A proven near answer to the still active ping ends any tracking stretch (matched by ping id); a near without
///   current fixes (the fallback verdict) or a far answer only settles the ping. A held exit's ping that goes
///   unanswered through its `answerWindow` leaves the decision to the last genuine heartbeat.
///
/// The phone counts as absent when the latest heartbeat is more than `staleAfter` seconds old and no near
/// answer arrived in the last `nearAnswerValidity` seconds, or while the watch tracks after a takeover, until
/// a heartbeat stamped after it. Arming starts the heartbeat clock, so a phone never heard from
/// counts as absent `staleAfter` after arming; before the first heartbeat it counts as present.
/// The policy never holds a position.
public struct WatchTrackingPolicy: Sendable, Hashable, Codable {
    public enum Event: Sendable, Hashable {
        /// The phone context's `stale_after_s`.
        case configure(staleAfter: TimeInterval)
        /// A phone heartbeat was observed at the event time.
        case heartbeat
        /// A timer tick: re-evaluates heartbeat staleness.
        case tick
        /// The wait for an answer to the presence ping is over (evaluated like a tick).
        case presenceTimeout
        /// A qualifying activity or distance signal.
        case moving
        /// The phone answered a ping, with the verdict the app took from it (`PresenceAnswer.verdict`).
        /// Matched by the ping id and by the watch's own arrival time, never by the phone's clock. `proven`: the
        /// near verdict rests on current fixes within `PresenceAnswer.farMetres` (`PresenceAnswer.provesNear`),
        /// not on the fallback; only a proven near ends a tracking stretch.
        case presenceAnswer(pingID: UUID, verdict: PresenceAnswer.Verdict, proven: Bool = false)
        /// The motion sensor reports the watch is still; a pending takeover is dropped.
        case stoppedMoving
        /// The first fix since a launch that found a recording (`awaitsFix`).
        case firstFix
        /// A point passed the spacing filter during a tracking stretch.
        case keptPoint
        /// The user arms tracking (Diagnostics screen).
        case arm
        /// The re-arm notification was tapped.
        case reArmTapped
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
        /// Post the single local re-arm notification.
        case postReArmNotification
        /// Send `activePing` to the phone (`PresenceReach.Route`); it answers with a `PresenceAnswer` and a
        /// fresh heartbeat once its app runs.
        case sendPresencePing
    }

    /// What the location layer should run for the current state.
    public enum LocationDemand: Sendable, Hashable {
        case none, dormant, full, sleeping
    }

    public private(set) var state: WatchState = .idle
    public private(set) var staleAfter: TimeInterval
    public private(set) var lastHeartbeat: Date?
    /// The stamp the phone gave that heartbeat, ahead of `lastHeartbeat` when its clock is (`HeartbeatFeed`).
    public internal(set) var lastHeartbeatSentAt: Date?
    public private(set) var phoneAbsent = false
    public private(set) var insideZone = false
    public private(set) var bootID: String?
    public private(set) var lastMovement: Date?
    /// When the presence ping went out; set while the watch waits for the phone to answer.
    public private(set) var pendingTakeoverSince: Date?
    /// The latest presence ping, kept until it is answered so its answer can be matched.
    public private(set) var activePing: PresencePing?
    /// When the watch took over (a far answer, or no answer in time), recorded once per tracking stretch.
    /// The phone counts as absent until a heartbeat stamped after it; the stretch's end clears it.
    public private(set) var elsewhereSince: Date?
    /// When the latest near answer arrived (by the watch's clock); the phone counts as present for
    /// `nearAnswerValidity` from then.
    public private(set) var answeredNearAt: Date?
    /// True when the last heartbeat was the phone's reply to a ping (decided when it arrived).
    public private(set) var heartbeatWasPingReply: Bool?
    /// When the latest presence ping was asked for.
    public private(set) var lastPingAt: Date?
    /// When arming started the heartbeat clock (used until the first heartbeat).
    public private(set) var armedAt: Date?
    /// When the stillness rule last ended full tracking; an activity report from before it is refuted.
    public private(set) var stillSince: Date?
    /// When a presence wait ran out without an answer while the watch was inside a zone: the takeover waits
    /// for the watch to leave the zone and happens at the exit. A heartbeat or a near answer clears it.
    public private(set) var heldInZoneSince: Date?
    /// The ping a takeover at a held zone exit waits on; while it can be answered, no heartbeat ends the stretch.
    public private(set) var exitTakeoverPing: UUID?
    /// A launch found this recording and no fix has arrived since. The process may have been gone for long, so the last
    /// movement says nothing about stillness, which is judged again from the first fix.
    public private(set) var awaitsFix: Bool?

    public init(staleAfter: TimeInterval) {
        self.staleAfter = staleAfter
    }

    /// The watch tracks after a takeover while the phone is in touch again, though not heard from since the
    /// takeover (for example after it answered from far away). The caption says the phone is elsewhere.
    public func isPhoneElsewhere(at now: Date) -> Bool {
        isTracking && elsewhereSince != nil && !isHeartbeatStale(at: now)
    }

    public var isTracking: Bool { state == .full || state == .zoneSleep }
    private var trackingState: WatchState { insideZone ? .zoneSleep : .full }

    public mutating func handle(_ event: Event, at now: Date) -> [Action] {
        let wasTracking = isTracking
        var actions: [Action] = []
        switch event {
        case let .configure(newStaleAfter):
            staleAfter = newStaleAfter
        case .heartbeat:
            heard(at: now)
        case .tick, .presenceTimeout:
            break
        case .moving, .keptPoint, .firstFix:
            noteMovement(event, at: now)
        case let .presenceAnswer(pingID, verdict, proven):
            answered(pingID, verdict: verdict, proven: proven, at: now)
        case .stoppedMoving:
            noteStill()
        case .arm, .reArmTapped, .stopPressed:
            actions = userAction(event, at: now)
        case .enteredZone, .leftZone:
            noteMovement(event, at: now)
            let leavingZone = event == .leftZone && insideZone
            setInsideZone(event == .enteredZone)
            if leavingZone { leftZoneWhileHeld(at: now) }
        case let .launched(newBootID):
            actions = launched(bootID: newBootID, at: now)
        }
        settleUnansweredExit(at: now)
        actions += evaluatePresence(at: now)
        actions += evaluateMotion(at: now)
        forgetStretch(wasTracking: wasTracking)
        return actions
    }

    /// Nothing from a tracking stretch outlives it: the takeover mark goes, and the ping that led to it, so its
    /// late answer is no longer matched, and the wait for a first fix. A near answer that ended the stretch keeps
    /// counting for its validity (a takeover clears `answeredNearAt`, so no other near answer is left at this point).
    private mutating func forgetStretch(wasTracking: Bool) {
        guard !isTracking else { return }
        elsewhereSince = nil
        guard wasTracking else { return }
        activePing = nil
        exitTakeoverPing = nil
        awaitsFix = nil
    }

    /// A moving signal, a kept point while tracking, or leaving a zone (a long zone sleep must not end
    /// in the stillness rule) counts as movement, and so does the first fix of a recording found at launch.
    private mutating func noteMovement(_ event: Event, at now: Date) {
        switch event {
        case .moving, .leftZone: lastMovement = now
        case .keptPoint where isTracking: lastMovement = now
        case .firstFix:
            if awaitsFix == true, state == .full { lastMovement = now }
            awaitsFix = nil
        default: break
        }
    }

    /// The watch is still while dormant. Movement is forgotten, so a pending takeover does not happen
    /// and no new ping is asked for until the watch moves again. Full tracking keeps its own stillness rule.
    private mutating func noteStill() {
        guard state == .dormant else { return }
        lastMovement = nil
        pendingTakeoverSince = nil
    }

    private mutating func evaluateMotion(at now: Date) -> [Action] {
        // A pending takeover lives only while dormant; a fresh heartbeat or an answer ends it.
        if state != .dormant { pendingTakeoverSince = nil }
        guard phoneAbsent || isTakeoverPending else { return [] }
        if state == .full, lastMovement == nil { lastMovement = now }
        guard let lastMovement, now >= lastMovement else { return [] }
        let elapsed = now.timeIntervalSince(lastMovement)
        if state == .dormant { return evaluateTakeover(moving: elapsed <= Self.movementWindow, at: now) }
        if state == .full, awaitsFix != true, elapsed >= Self.stillAfter {
            state = .dormant
            stillSince = now
            return [.flush]
        }
        return []
    }

    private mutating func userAction(_ event: Event, at now: Date) -> [Action] {
        switch event {
        case .arm:
            if !isTracking { rearm(at: now) }
        case .reArmTapped:
            if state == .needsReArm { rearm(at: now) }
        case .stopPressed:
            forgetPresence()
            defer { state = .stopped }
            return isTracking ? [.flush] : []
        default:
            break
        }
        return []
    }

    private mutating func setInsideZone(_ inside: Bool) {
        insideZone = inside
        if inside, state == .full { state = .zoneSleep }
        if !inside, state == .zoneSleep { state = .full }
    }

    private mutating func launched(bootID newBootID: String, at now: Date) -> [Action] {
        // A state armed by a build without the arming clock: the clock starts at this launch.
        if armedAt == nil, lastHeartbeat == nil, state == .dormant || isTracking { armedAt = now }
        let restarted = bootID != nil && bootID != newBootID
        bootID = newBootID
        awaitsFix = !restarted && state == .full ? true : nil
        guard restarted else { return [] }
        return afterRestart()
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
        lastPingAt = nil
        elsewhereSince = nil
        answeredNearAt = nil
        heldInZoneSince = nil
        exitTakeoverPing = nil
    }

    private mutating func afterRestart() -> [Action] {
        switch state {
        case .dormant, .full, .zoneSleep:
            state = .needsReArm
            return [.postReArmNotification]
        default:
            // Not armed, already stopped, or already in a re-arm episode: no new notification.
            return []
        }
    }

    private mutating func evaluatePresence(at now: Date) -> [Action] {
        let absent = isPhoneAbsent(at: now)
        guard absent != phoneAbsent else { return [] }
        phoneAbsent = absent
        if absent { return [] }
        guard isTracking else { return [] }
        state = .dormant
        return [.flush]
    }
}

/// The presence ping, its answer and the activity bound.
extension WatchTrackingPolicy {
    /// Dormant, phone absent: the first movement asks for one presence ping; tracking starts only when
    /// `presenceWait` has passed without an answer or a heartbeat and the watch is still moving.
    private mutating func evaluateTakeover(moving: Bool, at now: Date) -> [Action] {
        guard let since = pendingTakeoverSince else {
            guard moving, phoneAbsent, heldInZoneSince == nil else { return [] }
            return startPing(at: now)
        }
        guard now.timeIntervalSince(since) >= Self.presenceWait else { return [] }
        pendingTakeoverSince = nil
        guard moving else { return [] }
        if insideZone {
            heldInZoneSince = now
        } else {
            takeOver(at: now)
        }
        return []
    }

    /// Start tracking at a held zone exit. Ignore heartbeats that would end the outing while its ping can be answered.
    private mutating func leftZoneWhileHeld(at now: Date) {
        guard heldInZoneSince != nil || presenceWaitExpired(at: now) else { return }
        heldInZoneSince = nil
        guard state == .dormant else { return }
        takeOver(at: now)
        exitTakeoverPing = activePing?.id
    }

    /// One ping at a time, and at most one per `pingInterval`.
    private mutating func startPing(at now: Date) -> [Action] {
        guard pendingTakeoverSince == nil else { return [] }
        if let lastPingAt, now >= lastPingAt, now.timeIntervalSince(lastPingAt) < Self.pingInterval { return [] }
        pendingTakeoverSince = now
        lastPingAt = now
        activePing = PresencePing(sentAt: now)
        return [.sendPresencePing]
    }

    /// Full tracking under A, with the takeover time recorded once for the stretch.
    private mutating func takeOver(at now: Date) {
        elsewhereSince = now
        answeredNearAt = nil
        heldInZoneSince = nil
        exitTakeoverPing = nil
        phoneAbsent = true
        state = trackingState
    }

    /// A heartbeat: a ping that waits no longer needs an answer, and a takeover from before the heartbeat's stamp
    /// no longer holds. A stamp from before the takeover leaves the stretch running, and so does any heartbeat
    /// while a held exit's ping can still be answered (only its answer, matched by id, ends that stretch).
    private mutating func heard(at now: Date) {
        // Decided against the ping that was current when this heartbeat arrived; a later ping must not
        // turn an old reply into an ordinary heartbeat.
        let reply = isPingReply(now)
        lastHeartbeat = now
        heartbeatWasPingReply = reply
        pendingTakeoverSince = nil
        heldInZoneSince = nil
        if let elsewhereSince, now > elsewhereSince, !reply, !awaitsExitAnswer(at: now) { self.elsewhereSince = nil }
    }

    /// A held exit's ping that went unanswered through its `answerWindow`: the last genuine heartbeat (not a ping
    /// reply) stamped after the takeover ends the stretch, as any heartbeat would have without the wait.
    private mutating func settleUnansweredExit(at now: Date) {
        guard exitTakeoverPing != nil, !awaitsExitAnswer(at: now) else { return }
        exitTakeoverPing = nil
        guard let elsewhereSince, let lastHeartbeat, lastHeartbeat > elsewhereSince,
              heartbeatWasPingReply != true else { return }
        self.elsewhereSince = nil
    }

    /// The phone answered the latest ping. Near: the phone counts as present for `nearAnswerValidity` (by the
    /// watch's clock), which is not a heartbeat; while the watch tracks, only a proven near ends the stretch. Far:
    /// a dormant watch that is moving takes over at once; while the watch tracks, it changes nothing. An answer to
    /// an older ping, or one later than `answerWindow`, changes nothing.
    private mutating func answered(_ pingID: UUID, verdict: PresenceAnswer.Verdict, proven: Bool, at now: Date) {
        guard acceptsAnswer(to: pingID, at: now) else { return }
        activePing = nil
        exitTakeoverPing = nil
        if isTracking {
            guard verdict == .near, proven else { return }
            elsewhereSince = nil
            answeredNearAt = now
            return
        }
        pendingTakeoverSince = nil
        guard verdict == .far else {
            answeredNearAt = now
            heldInZoneSince = nil
            return
        }
        guard state == .dormant, let lastMovement, now >= lastMovement,
              now.timeIntervalSince(lastMovement) <= Self.movementWindow else { return }
        takeOver(at: now)
    }
}
