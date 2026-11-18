import Foundation

/// The watch's tracking decisions for mechanisms A and B as a pure state machine. The app feeds it
/// events with the current time, persists it between launches and drives Core Location from
/// `locationDemand`; the returned actions are the one-off side effects.
///
/// - A (zero touch): `arm` starts a dormant session. Movement while the heartbeat is stale does not start
///   full tracking at once: the policy asks for one presence ping (`sendPresencePing`, the ping in
///   `activePing`) and waits `presenceWait` seconds. The phone's answer decides (`presenceAnswer`): near
///   keeps the watch dormant, far takes over at once. A fresh heartbeat without an answer also counts as
///   near; no answer at all, with the watch still moving, takes over. A dormant fix that moved away from where
///   the phone last answered from (`movedFromPhone`) asks again even while the heartbeat is fresh. The
///   heartbeat returning stops full tracking and flushes, unless an answer put the phone far away
///   (`farSince`): then only an answer that puts it near does. The first launch after a watch
///   restart, while armed, enters `needsReArm` and asks for exactly one notification per episode
///   (the episode ends at the re-arm tap); `reArmTapped` returns to dormant.
/// - B (one press): `startPressed` starts full tracking; while not tracking, the phone going absent
///   nudges once per absence; the heartbeat returning stops tracking by itself and flushes.
/// - Both: inside a zone, tracking sleeps its GPS (`zoneSleep`) and wakes on leaving.
///
/// The phone counts as absent when the latest heartbeat is more than `staleAfter` seconds old, or an answer
/// put it far away. Under A, arming starts the heartbeat clock, so a phone never heard from counts as absent
/// `staleAfter` after arming; before the first heartbeat, and under B, it counts as present.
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
        /// A: a dormant fix more than the distance threshold from where the phone last answered from; asks
        /// the phone again even while the heartbeat is fresh.
        case movedFromPhone
        /// A: the phone answered the ping `id`; `near` is the verdict of `PresenceAnswer.verdict(watch:)`.
        /// Matched by id and by the watch's own arrival time, never by the phone's clock.
        case presenceAnswer(id: UUID, near: Bool)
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
    /// A: when an answer put the phone far away, or the watch took over with the heartbeat fresh; nil while
    /// heartbeats count. Cleared by an answer that puts the phone near, arming, stopping or a mode change.
    public private(set) var farSince: Date?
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
        farSince != nil || isHeartbeatStale(at: now)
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
            lastHeartbeat = now
            // A fresh heartbeat while a ping waits counts as near, unless an answer already put the phone far.
            if farSince == nil { pendingTakeoverSince = nil }
        case .tick, .presenceTimeout:
            break
        case .moving, .keptPoint:
            noteMovement(event, at: now)
        case .movedFromPhone, .presenceAnswer:
            actions = presence(event, at: now)
        case .stoppedMoving:
            noteStill()
        case .arm, .reArmTapped, .startPressed, .stopPressed:
            actions = userAction(event, at: now)
        case .enteredZone, .leftZone:
            noteMovement(event, at: now)
            setInsideZone(event == .enteredZone)
        case let .launched(newBootID):
            actions = launched(bootID: newBootID)
        }
        actions += evaluatePresence(at: now)
        actions += evaluateMotion(at: now)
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

    private mutating func launched(bootID newBootID: String) -> [Action] {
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

    /// Drops the ping, its wait and a far verdict.
    private mutating func forgetPresence() {
        pendingTakeoverSince = nil
        activePing = nil
        farSince = nil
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

    /// Dormant, phone absent: the first movement asks for one presence ping; tracking starts only when
    /// `presenceWait` has passed without an answer or a fresh heartbeat and the watch is still moving.
    private mutating func evaluateTakeover(moving: Bool, at now: Date) -> [Action] {
        guard let since = pendingTakeoverSince else {
            guard moving, phoneAbsent else { return [] }
            return startPing(at: now)
        }
        guard now.timeIntervalSince(since) >= Self.presenceWait else { return [] }
        pendingTakeoverSince = nil
        if moving { takeOver(at: now) }
        return []
    }

    private mutating func startPing(at now: Date) -> [Action] {
        pendingTakeoverSince = now
        activePing = PresencePing(sentAt: now)
        return [.sendPresencePing]
    }

    /// Full tracking under A. With the heartbeat still fresh (the ping after `movedFromPhone` went
    /// unanswered), heartbeats alone must not end it, so the phone counts as far until it answers near.
    private mutating func takeOver(at now: Date) {
        if !isHeartbeatStale(at: now), farSince == nil { farSince = now }
        phoneAbsent = true
        state = trackingState
    }

    private mutating func presence(_ event: Event, at now: Date) -> [Action] {
        switch event {
        case .movedFromPhone:
            return movedFromPhone(at: now)
        case let .presenceAnswer(id, near):
            answered(id: id, near: near, at: now)
        default:
            break
        }
        return []
    }

    /// A dormant fix moved away from where the phone answered from: ask again, at once, even with a fresh
    /// heartbeat, but not while a ping waits for its answer. With the phone already absent the ordinary
    /// movement rule asks.
    private mutating func movedFromPhone(at now: Date) -> [Action] {
        guard mode == .a, state == .dormant else { return [] }
        lastMovement = now
        if phoneAbsent || isTakeoverPending { return [] }
        if let activePing, now.timeIntervalSince(activePing.sentAt) < Self.answerWindow { return [] }
        return startPing(at: now)
    }

    /// The phone answered the latest ping. Near: the phone counts as heard now (by the watch's clock), so the
    /// watch stays dormant or stops tracking. Far: heartbeats no longer count, and a dormant watch that is
    /// moving takes over at once. An answer to an older ping, or one later than `answerWindow`, changes nothing.
    private mutating func answered(id: UUID, near: Bool, at now: Date) {
        guard acceptsAnswer(to: id, at: now) else { return }
        activePing = nil
        pendingTakeoverSince = nil
        if near {
            farSince = nil
            lastHeartbeat = max(lastHeartbeat ?? now, now)
            return
        }
        if farSince == nil { farSince = now }
        guard state == .dormant, let lastMovement, now >= lastMovement,
              now.timeIntervalSince(lastMovement) <= Self.movementWindow else { return }
        takeOver(at: now)
    }
}
