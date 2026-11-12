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

    static func shouldFeed(_ stamp: Date, policy: WatchTrackingPolicy, now: Date) -> Bool {
        if let last = policy.lastHeartbeat, stamp <= last { return false }
        // Already stale while the phone counts as absent: feeding it at its own time would mark the phone
        // present for an instant and stop tracking, then start it again at the tick. It changes nothing else.
        if policy.phoneAbsent, now.timeIntervalSince(stamp) > policy.staleAfter { return false }
        return true
    }
}

/// Decides when the watch enters and leaves a zone from its fixes. Entering needs a fix inside a circle
/// with a known accuracy of `enterAccuracyLimit` or better; leaving needs a fix outside every circle by
/// more than `exitMarginMetres`, so a low-accuracy fix near the rim does not flap in and out.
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
            guard accuracy >= 0, let gap = zones.distanceToEdge(coordinate), gap > Self.exitMarginMetres else { return nil }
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

/// What starts an action, and the touches it costs (`tracking_start` in tools/pilot/README.md).
enum PilotTrigger: String, Sendable {
    /// The policy itself, for example a stale heartbeat under A.
    case auto
    case actionButton = "action_button"
    case complication
    /// A button in the watch app: opening the app and the tap.
    case app

    var touches: Int {
        switch self {
        case .auto: 0
        case .actionButton, .complication: 1
        case .app: 2
        }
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

extension WatchMode {
    /// The mechanism as the pilot report spells it.
    var mechanism: String { rawValue.uppercased() }
}
