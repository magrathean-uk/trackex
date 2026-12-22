import Foundation
import TrackexCore
import TrackexWatchSync

/// Feeds a received phone context into `WatchTrackingPolicy` at the context's own `heartbeat_at`, never at
/// the time it arrived, so a stale context the watch receives at launch (WatchConnectivity hands over the
/// last one it holds) is never taken as a fresh heartbeat (M01-T03 review). Presence is then evaluated at
/// `now` with a tick.
enum HeartbeatFeed {
    struct Outcome: Equatable {
        /// The heartbeat reached the policy; false for an older, repeated or already-stale-while-absent one.
        var fed: Bool
        var actions: [WatchTrackingPolicy.Action]
    }

    static func apply(heartbeatAt: Date, to policy: inout WatchTrackingPolicy, now: Date) -> Outcome {
        // A phone clock ahead of the watch must not stretch presence into the future.
        let stamp = min(heartbeatAt, now)
        var actions: [WatchTrackingPolicy.Action] = []
        let fed = shouldFeed(stamp, policy: policy, now: now)
        if fed { actions += policy.handle(.heartbeat, at: stamp) }
        actions += policy.handle(.tick, at: now)
        return Outcome(fed: fed, actions: actions)
    }

    /// The phone drops a context older than the last it sent by less than this as overtaken (`WatchConnectivityLink`);
    /// a larger step back is a clock correction, which goes out, so the watch takes it too.
    static let clockCorrection: TimeInterval = 60

    static func shouldFeed(_ stamp: Date, policy: WatchTrackingPolicy, now: Date) -> Bool {
        if let last = policy.lastHeartbeat, stamp <= last {
            // A heartbeat far behind the last one is a phone clock set back, and only counts while it is recent here:
            // an old context handed over late stays refused. Without this every heartbeat is refused until the phone
            // clock passes the last stamp.
            guard last.timeIntervalSince(stamp) >= clockCorrection, now.timeIntervalSince(stamp) <= clockCorrection else {
                return false
            }
        }
        // Already stale while the phone counts as absent: feeding it at its own time would mark the phone
        // present for an instant and stop tracking, then start it again at the tick. It changes nothing else.
        if policy.phoneAbsent, now.timeIntervalSince(stamp) > policy.staleAfter { return false }
        return true
    }
}

/// Decides when the watch enters and leaves a zone from its fixes. Entering needs a fix inside a circle
/// with a known accuracy of `enterAccuracyLimit` or better; leaving needs a fix outside every circle by
/// more than `exitMarginMetres` and its own accuracy, so a low-accuracy fix does not flap in and out.
struct ZoneSleepTracker: Codable, Hashable {
    enum Transition: Hashable {
        case enter(ZoneCircle)
        case exit(ZoneCircle)
    }

    static let enterAccuracyLimit: Double = 100
    static let exitMarginMetres: Double = 20

    /// The circle the watch entered, nil while outside.
    private(set) var current: ZoneCircle?

    mutating func update(coordinate: Coordinate, accuracy: Double, zones: ZoneSet) -> Transition? {
        if let current {
            if !zones.circles.contains(current) { return leave(current) }
            guard accuracy >= 0, let gap = zones.distanceToEdge(coordinate), gap > Self.exitMarginMetres + accuracy else { return nil }
            return leave(current)
        }
        guard accuracy >= 0, accuracy <= Self.enterAccuracyLimit, let circle = Self.deepest(coordinate, zones) else { return nil }
        self.current = circle
        return .enter(circle)
    }

    /// The zones changed: leaving a circle that no longer exists.
    mutating func zonesChanged(_ zones: ZoneSet) -> Transition? {
        guard let current, !zones.circles.contains(current) else { return nil }
        return leave(current)
    }

    /// The circle containing `coordinate` most deeply, if any.
    static func deepest(_ coordinate: Coordinate, _ zones: ZoneSet) -> ZoneCircle? {
        zones.circles
            .compactMap { circle -> (ZoneCircle, Double)? in
                guard let gap = ZoneSet(circles: [circle]).distanceToEdge(coordinate), gap < 0 else { return nil }
                return (circle, gap)
            }
            .min { $0.1 < $1.1 }?.0
    }

    private mutating func leave(_ circle: ZoneCircle) -> Transition {
        current = nil
        return .exit(circle)
    }
}

/// The boot the app runs in. `kern.boottime` moves by a few seconds when the clock is corrected, so a boot
/// time within `toleranceSeconds` of the stored one is the same boot and keeps its identifier.
struct BootRecord: Codable, Hashable {
    var id: String
    var bootTime: TimeInterval

    static let toleranceSeconds: TimeInterval = 120

    /// The record for this launch and whether the watch restarted since `stored` (false at first launch).
    static func resolve(stored: BootRecord?, bootTime: TimeInterval) -> (record: BootRecord, restarted: Bool) {
        if let stored, abs(stored.bootTime - bootTime) <= toleranceSeconds { return (stored, false) }
        return (BootRecord(id: String(Int(bootTime.rounded())), bootTime: bootTime), stored != nil)
    }

    /// Seconds since 1970 at which the system booted.
    static func currentBootTime() -> TimeInterval {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 {
            return TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000
        }
        return Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
    }
}

extension WatchTrackingPolicy {
    var isTracking: Bool { state == .full || state == .zoneSleep }

    /// An outing lasts while the phone is absent or the watch is tracking.
    var isOuting: Bool { phoneAbsent || isTracking }
}

extension WatchTrackingPolicy.LocationDemand {
    var name: String {
        switch self {
        case .none: "none"
        case .dormant: "dormant"
        case .full: "full"
        case .sleeping: "sleeping"
        }
    }
}

enum PilotLog {
    /// The mechanism as the pilot report spells it; zero touch is the only one built.
    static let mechanism = "A"
}

/// The pilot's session lines for one policy change, as `tools/pilot/report.py` reads them
/// (tools/pilot/README.md). An outing opens when tracking starts and closes once the phone is back and the
/// watch no longer tracks; a dormant session is each stretch in the `dormant` state.
enum SessionTransition: Equatable {
    case outingStart
    case trackingStart
    case dormantStart
    case dormantEnd(reason: String)
    case outingEnd

    /// The lines in the order they are written; `outingOpen` says whether an outing is already open.
    static func between(
        _ before: WatchTrackingPolicy, _ after: WatchTrackingPolicy, reason: String, outingOpen: Bool
    ) -> [SessionTransition] {
        var lines: [SessionTransition] = []
        let starting = !before.isTracking && after.isTracking
        if starting, !outingOpen { lines.append(.outingStart) }
        if before.state == .dormant, after.state != .dormant {
            lines.append(.dormantEnd(reason: dormantEndReason(after.state, reason: reason)))
        }
        if starting { lines.append(.trackingStart) }
        if before.state != .dormant, after.state == .dormant { lines.append(.dormantStart) }
        if outingOpen || starting, !after.isOuting { lines.append(.outingEnd) }
        return lines
    }

    private static func dormantEndReason(_ next: WatchState, reason: String) -> String {
        switch next {
        case .full, .zoneSleep: "phone_absent"
        case .needsReArm: "watch_restart"
        case .stopped: "stopped"
        case .idle: "mode_change"
        case .dormant: reason
        }
    }
}

/// Whether a watch fix becomes a track point, and when its zone transition reaches the policy.
enum FixAdmission {
    /// An exit that ends a held wait takes over at this very fix, so the policy hears of it before the point
    /// decision; any other transition reaches it after (a fix that enters a zone is never a point anyway). A wait
    /// that ran out at this fix's time but whose timer has not fired yet counts as held, or the exit fix would be
    /// decided against a dormant policy and dropped.
    static func appliesFirst(_ transition: ZoneSleepTracker.Transition?, policy: WatchTrackingPolicy, at now: Date) -> Bool {
        guard case .exit = transition else { return false }
        return policy.exitTakesOver(at: now)
    }

    /// A fix taken at full accuracy while the policy tracks, or the exit fix a held takeover started at: that one
    /// was taken under the dormant demand, so it needs a usable accuracy. Never a fix that enters a zone.
    static func admits(
        takenUnder: WatchTrackingPolicy.LocationDemand, exitTakeover: Bool, policy: WatchTrackingPolicy,
        transition: ZoneSleepTracker.Transition?, accuracy: Double
    ) -> Bool {
        if case .enter = transition { return false }
        guard policy.state == .full else { return false }
        if takenUnder == .full { return true }
        return exitTakeover && accuracy >= 0 && accuracy <= WatchTrackingPolicy.usableAccuracy
    }

    /// The admission of one fix, in the order `WatchTracker.received` runs it.
    struct Decision: Equatable {
        /// The fix is a point candidate: it goes on to `keep`.
        let admitted: Bool
        /// The fix is the exit a held takeover started at, the outing's anchor.
        let exitTakeover: Bool
        /// A transition still to reach the policy, after the point decision.
        let later: ZoneSleepTracker.Transition?
    }

    /// The production order, shared with the tests: a held exit reaches the policy through `apply` first, so the
    /// policy (read again through `policy`) already tracks when the point decision runs; any other transition is
    /// returned in `later` for the caller to apply after its point work.
    static func decide( // swiftlint:disable:this function_parameter_count
        _ transition: ZoneSleepTracker.Transition?, takenUnder: WatchTrackingPolicy.LocationDemand, accuracy: Double,
        policy: () -> WatchTrackingPolicy, at now: Date, apply: (ZoneSleepTracker.Transition) -> Void
    ) -> Decision {
        let exitFirst = appliesFirst(transition, policy: policy(), at: now)
        if exitFirst, let transition { apply(transition) }
        let exitTakeover = exitFirst && policy().state == .full
        let admitted = admits(
            takenUnder: takenUnder, exitTakeover: exitTakeover, policy: policy(), transition: transition, accuracy: accuracy)
        return Decision(admitted: admitted, exitTakeover: exitTakeover, later: exitFirst ? nil : transition)
    }

    /// How an admitted point is kept: the exit fix of a held takeover is the outing's anchor, kept even where
    /// spacing would drop it (its accuracy is already bounded by `admits`); any other point passes `PointSpacing`.
    static func keep(_ point: Point, exitTakeover: Bool, spacing: inout PointSpacing) -> PointSpacing.Keep? {
        exitTakeover ? spacing.anchor(point) : spacing.keep(point, holdAfter: PointSpacing.watchHoldSeconds)
    }
}

/// How a pending takeover ended, for the `presence_end` line (tools/pilot/README.md).
enum PresenceOutcome: String, Equatable {
    case phoneNearby = "phone_nearby"
    case phoneFar = "phone_far"
    case takeover
    case notMoving = "not_moving"
    /// The wait ran out inside a zone: the takeover waits for the watch to leave it.
    case heldInZone = "held_in_zone"
    case cancelled

    /// The reason `WatchTracker` dispatches a far answer with.
    static let farReason = "phone_far"

    /// The outcome when the change from `before` to `after` ended a pending takeover, otherwise nil.
    static func between(_ before: WatchTrackingPolicy, _ after: WatchTrackingPolicy, reason: String) -> PresenceOutcome? {
        guard before.isTakeoverPending, !after.isTakeoverPending else { return nil }
        if reason == farReason, after.isTracking { return .phoneFar }
        if !after.phoneAbsent { return .phoneNearby }
        if after.isTracking { return .takeover }
        if after.heldInZoneSince != nil { return .heldInZone }
        return after.state == .dormant ? .notMoving : .cancelled
    }

    /// An undelivered ping is withdrawn only when nobody needs it: the watch stopped moving or tracking was
    /// stopped. After a takeover its late delivery wakes the phone, whose context then ends tracking, and after
    /// a heartbeat alone its answer still shows whether the phone is near.
    var withdrawsPing: Bool { self == .notMoving || self == .cancelled }
}

/// The numbers behind the fixes of about a minute, for the `fix_summary` line, which carries no position.
/// A summary holds the fixes of one location demand only.
struct FixSummary: Equatable {
    /// One fix as the summary counts it.
    struct Sample {
        var accuracy: Double
        var fromPhone: Bool
        var fullAccuracy: Bool
        var kept: Bool
        /// The watch was already inside a zone when the fix arrived.
        var insideZone: Bool
    }

    static let interval: TimeInterval = 60

    private(set) var since: Date?
    private(set) var demand: String?
    private(set) var fixes = 0
    private(set) var keptFixes = 0
    private(set) var fullAccuracyFixes = 0
    private(set) var phoneFixes = 0
    /// Full-accuracy fixes taken while the watch was already inside a zone (its GPS should be asleep).
    private(set) var fullInZoneFixes = 0
    private var accuracies: [Double] = []

    var isEmpty: Bool { fixes == 0 }

    mutating func add(_ sample: Sample, demand: String, at now: Date) {
        if since == nil { since = now }
        self.demand = demand
        fixes += 1
        if sample.kept { keptFixes += 1 }
        if sample.fullAccuracy { fullAccuracyFixes += 1 }
        if sample.fromPhone { phoneFixes += 1 }
        if sample.fullAccuracy, sample.insideZone { fullInZoneFixes += 1 }
        if sample.accuracy >= 0 { accuracies.append(sample.accuracy) }
    }

    func isDue(at now: Date) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) >= Self.interval
    }

    var medianAccuracy: Double? {
        guard !accuracies.isEmpty else { return nil }
        let sorted = accuracies.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    var bestAccuracy: Double? { accuracies.min() }

    func fields(at now: Date) -> [String: DiagnosticsValue] {
        var fields: [String: DiagnosticsValue] = [
            "event": .string("fix_summary"), "fixes": .int(fixes), "kept": .int(keptFixes),
            "full_accuracy": .int(fullAccuracyFixes), "gps": .int(fixes - phoneFixes), "phone": .int(phoneFixes),
            "full_in_zone": .int(fullInZoneFixes), "demand": .string(demand ?? "none"),
            "window_s": .double(since.map { now.timeIntervalSince($0) } ?? 0)
        ]
        if let medianAccuracy { fields["accuracy_median"] = .double(medianAccuracy) }
        if let bestAccuracy { fields["accuracy_best"] = .double(bestAccuracy) }
        return fields
    }
}
