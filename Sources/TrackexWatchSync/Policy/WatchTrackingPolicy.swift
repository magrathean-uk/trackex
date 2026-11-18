import Foundation

/// The watch's tracking decisions for mechanisms A and B as a pure state machine. The app feeds it
/// events with the current time, persists it between launches and drives Core Location from
/// `locationDemand`; the returned actions are the one-off side effects.
///
/// - A (zero touch): `arm` starts a dormant session. Movement while the heartbeat is stale does not start
///   full tracking at once: the policy asks for one presence ping (`sendPresencePing`, the ping in
///   `activePing`) and waits `presenceWait` seconds. The phone's answer decides (`presenceAnswer`): near
///   keeps the watch dormant, far takes over at once. A fresh heartbeat without an answer also counts as
///   near; no answer at all, with the watch still moving, takes over. A dormant fix more than `awayMetres`
///   plus its accuracy from `presenceAnchor` (where the phone was last heard or answered from) asks again
///   even while the heartbeat is fresh. At most one ping waits at a time, and pings go out at most once per
///   `pingInterval`. Full tracking ends when a heartbeat arrives or by the stillness rule. The first launch
///   after a watch restart, while armed, enters `needsReArm` and asks for exactly one notification per
///   episode (the episode ends at the re-arm tap); `reArmTapped` returns to dormant.
/// - B (one press): `startPressed` starts full tracking; while not tracking, the phone going absent
///   nudges once per absence; the heartbeat returning stops tracking by itself and flushes.
/// - Both: inside a zone, tracking sleeps its GPS (`zoneSleep`) and wakes on leaving.
///
/// The phone counts as absent when the latest heartbeat is more than `staleAfter` seconds old, or while the
/// watch tracks after a takeover with the heartbeat still fresh, until the next heartbeat (`elsewhereSince`).
/// Under A, arming starts the heartbeat clock, so a phone never heard from counts as absent `staleAfter`
/// after arming; before the first heartbeat, and under B, it counts as present.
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
        /// A qualifying activity or distance signal.
        case moving
        /// A: the watch's position: every dormant fix, and its current position right after a heartbeat.
        case position(PresenceAnswer.Fix)
        /// A: the phone answered a ping, with `watch` the watch's current position for the verdict. Matched by
        /// the ping id and by the watch's own arrival time, never by the phone's clock.
        case presenceAnswer(PresenceAnswer, watch: PresenceAnswer.Fix?)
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
        /// A: send `activePing` to the phone through a queued transfer that wakes its app; it answers with a
        /// `PresenceAnswer` and a fresh heartbeat.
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
    /// A: when the current tracking stretch began from a far answer, or from no answer while the heartbeat was
    /// still fresh. The phone counts as absent until a heartbeat from after it; the stretch's end clears it.
    public private(set) var elsewhereSince: Date?
    /// A: where the phone was last heard or answered from: the phone's fix from the latest answer, otherwise
    /// the watch's position at that answer or at the latest fresh heartbeat. Every answer and heartbeat
    /// replaces it; without a position the next dormant fix while the phone is heard sets it.
    public private(set) var presenceAnchor: PresenceAnswer.Fix?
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
        elsewhereSince != nil || isHeartbeatStale(at: now)
    }

    private func isHeartbeatStale(at now: Date) -> Bool {
        guard let reference = lastHeartbeat ?? (mode == .a ? armedAt : nil) else { return false }
        return now.timeIntervalSince(reference) > staleAfter
    }

    private var isTracking: Bool { state == .full || state == .zoneSleep }
    private var trackingState: WatchState { insideZone ? .zoneSleep : .full }

    public mutating func handle(_ event: Event, at now: Date) -> [Action] {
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
        case .position, .presenceAnswer:
            actions = presence(event, at: now)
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
        if !isTracking { elsewhereSince = nil }
        return actions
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

    /// Drops the ping, its wait, the takeover mark and the anchor.
    private mutating func forgetPresence() {
        pendingTakeoverSince = nil
        activePing = nil
        lastPingAt = nil
        elsewhereSince = nil
        presenceAnchor = nil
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
    /// `presenceWait` has passed without an answer or a fresh heartbeat and the watch is still moving.
    private mutating func evaluateTakeover(moving: Bool, at now: Date) -> [Action] {
        guard let since = pendingTakeoverSince else {
            guard moving, phoneAbsent else { return [] }
            return startPing(at: now)
        }
        guard now.timeIntervalSince(since) >= Self.presenceWait else { return [] }
        pendingTakeoverSince = nil
        if moving { takeOver(far: false, at: now) }
        return []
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

    /// Full tracking under A. With a far answer, or with the heartbeat still fresh, the phone counts as absent
    /// until the next heartbeat.
    private mutating func takeOver(far: Bool, at now: Date) {
        if far || !isHeartbeatStale(at: now) { elsewhereSince = now }
        phoneAbsent = true
        state = trackingState
    }

    /// A heartbeat: a ping that waits counts as answered near, a takeover from before it no longer holds, and
    /// the anchor moves to the watch's position, which the app reports next (`position`).
    private mutating func heard(at now: Date) {
        lastHeartbeat = now
        pendingTakeoverSince = nil
        if let elsewhereSince, now >= elsewhereSince { self.elsewhereSince = nil }
        if mode == .a { presenceAnchor = nil }
    }

    private mutating func presence(_ event: Event, at now: Date) -> [Action] {
        switch event {
        case let .position(fix):
            return position(fix, at: now)
        case let .presenceAnswer(answer, watch):
            answered(answer, watch: watch, at: now)
        default:
            break
        }
        return []
    }

    /// A dormant fix while the phone is heard: it anchors presence when there is no anchor yet, and asks the
    /// phone again when it lies more than `awayMetres` plus its accuracy from the anchor. With the phone
    /// absent the ordinary movement rule asks instead.
    private mutating func position(_ fix: PresenceAnswer.Fix, at now: Date) -> [Action] {
        guard mode == .a, state == .dormant, Self.isUsable(watch: fix), !isPhoneAbsent(at: now) else { return [] }
        guard let presenceAnchor else {
            if lastHeartbeat != nil { self.presenceAnchor = fix }
            return []
        }
        let slack = fix.horizontalAccuracy + presenceAnchor.horizontalAccuracy
        guard fix.distance(to: presenceAnchor) > Self.awayMetres + slack else { return [] }
        lastMovement = now
        return startPing(at: now)
    }

    /// The phone answered the latest ping; the answer anchors presence at the phone's fix, otherwise at the
    /// watch's position. Near: the phone counts as heard now (by the watch's clock), so the watch stays
    /// dormant or stops tracking. Far: a dormant watch that is moving takes over at once, like a timeout. An
    /// answer to an older ping, or one later than `answerWindow`, changes nothing.
    private mutating func answered(_ answer: PresenceAnswer, watch: PresenceAnswer.Fix?, at now: Date) {
        guard acceptsAnswer(to: answer.pingID, at: now) else { return }
        activePing = nil
        pendingTakeoverSince = nil
        let phone = answer.fix.flatMap { $0.isUsable ? $0 : nil }
        presenceAnchor = phone ?? (Self.isUsable(watch: watch) ? watch : nil)
        guard answer.verdict(watch: watch) == .far else {
            lastHeartbeat = max(lastHeartbeat ?? now, now)
            elsewhereSince = nil
            return
        }
        if isTracking {
            if elsewhereSince == nil { elsewhereSince = now }
            return
        }
        guard state == .dormant, let lastMovement, now >= lastMovement,
              now.timeIntervalSince(lastMovement) <= Self.movementWindow else { return }
        takeOver(far: true, at: now)
    }
}
