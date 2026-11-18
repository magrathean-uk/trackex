import Foundation

/// The watch's tracking decisions for mechanisms A and B as a pure state machine. The app feeds it
/// events with the current time, persists it between launches and drives Core Location from
/// `locationDemand`; the returned actions are the one-off side effects.
///
/// - A (zero touch): `arm` starts a dormant session. Movement while the heartbeat is stale does not start
///   full tracking at once: the policy asks for one presence ping (`sendPresencePing`) and waits
///   `presenceWait` seconds. A fresh heartbeat in that time means the phone is nearby and the watch stays
///   dormant; otherwise, with the watch still moving, it switches to full tracking. The heartbeat
///   returning stops full tracking and flushes. The first launch after a watch
///   restart, while armed, enters `needsReArm` and asks for exactly one notification per episode
///   (the episode ends at the re-arm tap); `reArmTapped` returns to dormant.
/// - B (one press): `startPressed` starts full tracking; while not tracking, the phone going absent
///   nudges once per absence; the heartbeat returning stops tracking by itself and flushes.
/// - Both: inside a zone, tracking sleeps its GPS (`zoneSleep`) and wakes on leaving.
///
/// The phone counts as absent when a heartbeat has been seen and the latest one is more than
/// `staleAfter` seconds old; before the first heartbeat it counts as present.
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
        /// A: ask the phone, through a queued transfer that wakes its app, for a fresh heartbeat.
        case sendPresencePing
    }

    /// How long a pending takeover waits for the phone to answer the presence ping.
    public static let presenceWait: TimeInterval = 30
    /// A movement signal at most this old counts as moving.
    public static let movementWindow: TimeInterval = 120
    /// Full tracking under A ends after this long without movement.
    public static let stillAfter: TimeInterval = 600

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

    /// A: the watch is moving with a stale heartbeat and waits for the phone to answer the presence ping.
    public var isTakeoverPending: Bool { pendingTakeoverSince != nil }

    public func isPhoneAbsent(at now: Date) -> Bool {
        guard let lastHeartbeat else { return false }
        return now.timeIntervalSince(lastHeartbeat) > staleAfter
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
        case .tick, .presenceTimeout:
            break
        case .moving, .keptPoint:
            noteMovement(event, at: now)
        case .stoppedMoving:
            noteStill()
        case .arm, .reArmTapped, .startPressed, .stopPressed:
            actions = userAction(event)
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
        // A pending takeover lives only while A is dormant with the phone absent; a fresh heartbeat ends it.
        if mode != .a || !phoneAbsent || state != .dormant { pendingTakeoverSince = nil }
        guard mode == .a, phoneAbsent else { return [] }
        if state == .full, lastMovement == nil { lastMovement = now }
        guard let lastMovement, now >= lastMovement else { return [] }
        let elapsed = now.timeIntervalSince(lastMovement)
        if state == .dormant { return evaluateTakeover(moving: elapsed <= Self.movementWindow, at: now) }
        if state == .full, elapsed >= Self.stillAfter {
            state = .dormant
            return [.flush]
        }
        return []
    }

    /// Dormant, phone absent: the first movement asks for one presence ping; tracking starts only when
    /// `presenceWait` has passed without a fresh heartbeat and the watch is still moving.
    private mutating func evaluateTakeover(moving: Bool, at now: Date) -> [Action] {
        guard let since = pendingTakeoverSince else {
            guard moving else { return [] }
            pendingTakeoverSince = now
            return [.sendPresencePing]
        }
        guard now.timeIntervalSince(since) >= Self.presenceWait else { return [] }
        pendingTakeoverSince = nil
        if moving { state = trackingState }
        return []
    }

    private mutating func userAction(_ event: Event) -> [Action] {
        switch event {
        case .arm:
            if mode == .a, !isTracking { rearm() }
        case .reArmTapped:
            if mode == .a, state == .needsReArm { rearm() }
        case .startPressed:
            if !isTracking { state = trackingState }
        case .stopPressed:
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
    private mutating func rearm() {
        state = .dormant
        phoneAbsent = false
        pendingTakeoverSince = nil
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
