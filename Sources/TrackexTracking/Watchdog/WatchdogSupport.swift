import Foundation
import Synchronization
import TrackexCore

/// Current alert identifiers and the legacy identifier removed on launch (interface 9).
public enum WatchdogIdentifiers {
    /// The Location off or downgraded alert, delivered at once.
    public static let locationAlert = "trackex.watchdog.location"
    /// Legacy build 3 identifier, removed on every launch.
    public static let leaveCircle = "trackex.watchdog.leave"
    public static let stoppedAlert = "trackex.watchdog.stopped"
    /// The timed alert armed during tracking and deferred by usable location fixes.
    public static let silentAlert = "trackex.watchdog.silent"
    /// The history could not be opened, so nothing is being saved (`StoreOpenAlert`).
    public static let storeAlert = "trackex.watchdog.store"
    public static let all: Set<String> = [locationAlert, leaveCircle, stoppedAlert, silentAlert, storeAlert]
}

/// What the phone engine is doing, for the silent-tracking alert.
public enum TrackingActivity: Sendable, Hashable {
    /// A stream is open and not paused: the phone is recording movement.
    case moving
    /// Recording went legitimately quiet.
    case quiet(QuietReason)

    public enum QuietReason: String, Sendable, Hashable {
        case stop
        case zoneSleep = "zone_sleep"
        case pause
    }
}

public enum WatchdogDefaults {
    /// Default radius of the leave circle in metres; the setting overrides it (the M01 gate records the final value).
    public static let leaveRadiusMetres: Double = 300
    /// A recorded point closer than this share of the radius to the trigger centre does not move it.
    public static let moveThresholdFraction: Double = 0.1
    /// Bounds the radius setting is clamped to, in metres.
    public static let minimumRadiusMetres: Double = 10
    public static let maximumRadiusMetres: Double = 5000
}

public enum WatchdogTrigger: Sendable, Hashable {
    /// Delivered immediately.
    case immediate
    /// Delivered this many seconds after scheduling, unless replaced or removed first.
    case after(seconds: TimeInterval)
}

public struct WatchdogNotification: Sendable, Hashable {
    public var identifier: String
    /// What a tap acts on; nil when it only opens the app.
    public var reason: WatchdogReason?
    public var title: String
    public var body: String
    public var trigger: WatchdogTrigger

    public init(identifier: String, reason: WatchdogReason?, title: String, body: String, trigger: WatchdogTrigger) {
        self.identifier = identifier
        self.reason = reason
        self.title = title
        self.body = body
        self.trigger = trigger
    }
}

/// What the notification centre did with an alert, for the log.
public enum WatchdogScheduleResult: Sendable, Hashable {
    /// Handed to the notification centre; `alertSetting` is the banner setting when known.
    case scheduled(alertSetting: String?)
    /// Notifications are not allowed for trackex (`status` is the authorisation status).
    case notAuthorised(String)
    /// The notification centre refused the request (`code` is the error's domain and code).
    case failed(String)
    /// Not added: the caller withdrew it right before the add (its cause was gone).
    case withdrawn
}

/// UserNotifications behind a protocol. Scheduling an identifier that is pending replaces it.
public protocol WatchdogNotificationCentre: Sendable {
    func schedule(_ notification: WatchdogNotification) async
    /// Schedules like `schedule` and reports what happened, so the watchdog can log it.
    func scheduleReporting(_ notification: WatchdogNotification) async -> WatchdogScheduleResult
    /// Schedules like `scheduleReporting`, but first asks `stillWanted` as late as it can, right before the
    /// add, and adds nothing (`.withdrawn`) when it answers false.
    func scheduleReporting(
        _ notification: WatchdogNotification, stillWanted: @escaping @Sendable () async -> Bool
    ) async -> WatchdogScheduleResult
    /// Whether a notification with this identifier is in Notification Centre; nil when unknown.
    func isDelivered(_ identifier: String) async -> Bool?
    /// Removes pending and delivered notifications with these identifiers.
    func remove(identifiers: [String]) async
    /// Why notifications are not allowed for trackex (`denied`, `not_determined`); nil when they are, or
    /// when that cannot be read.
    func notificationRefusal() async -> String?
}

extension WatchdogNotificationCentre {
    public func scheduleReporting(_ notification: WatchdogNotification) async -> WatchdogScheduleResult {
        await schedule(notification)
        return .scheduled(alertSetting: nil)
    }

    public func scheduleReporting(
        _ notification: WatchdogNotification, stillWanted: @escaping @Sendable () async -> Bool
    ) async -> WatchdogScheduleResult {
        guard await stillWanted() else { return .withdrawn }
        return await scheduleReporting(notification)
    }

    public func isDelivered(_ identifier: String) async -> Bool? { nil }

    public func notificationRefusal() async -> String? { nil }
}

/// The leave-circle radius setting.
public protocol WatchdogSettings: Sendable {
    /// Metres; a value outside 10 to 5000 is clamped by the watchdog.
    func leaveRadiusMetres() -> Double?
}

public struct DefaultWatchdogSettings: WatchdogSettings {
    public init() {}
    public func leaveRadiusMetres() -> Double? { nil }
}

/// Alert episodes outlive the process. Location restoration ends the Location episode; a new
/// recorded phone point ends the stopped episode.
public protocol WatchdogEpisodeStore: Sendable {
    func isLocationEpisodeOpen() -> Bool
    func setLocationEpisodeOpen(_ open: Bool)
    func isStoppedEpisodeOpen() -> Bool
    func setStoppedEpisodeOpen(_ open: Bool)
    /// An explicit stop happened and no stopped episode opened since it: the next launch removes any
    /// stopped alert and episode left from before the stop.
    func isStopPending() -> Bool
    func setStopPending(_ pending: Bool)
}

/// Process-lifetime store, the default for tests; the app passes `UserDefaultsWatchdogEpisodeStore`.
public final class InMemoryWatchdogEpisodeStore: WatchdogEpisodeStore {
    private let value = Mutex(false)
    private let stopped = Mutex(false)
    private let stopPending = Mutex(false)
    public init() {}
    public func isLocationEpisodeOpen() -> Bool { value.withLock { $0 } }
    public func setLocationEpisodeOpen(_ open: Bool) { value.withLock { $0 = open } }
    public func isStoppedEpisodeOpen() -> Bool { stopped.withLock { $0 } }
    public func setStoppedEpisodeOpen(_ open: Bool) { stopped.withLock { $0 = open } }
    public func isStopPending() -> Bool { stopPending.withLock { $0 } }
    public func setStopPending(_ pending: Bool) { stopPending.withLock { $0 = pending } }
}

/// Persists the episode in `UserDefaults` (a Bool, no coordinates).
public struct UserDefaultsWatchdogEpisodeStore: WatchdogEpisodeStore {
    nonisolated(unsafe) private let defaults: UserDefaults
    private static let key = "trackex.watchdog.locationEpisodeOpen"
    private static let stoppedKey = "trackex.watchdog.stoppedEpisodeOpen"
    private static let stopPendingKey = "trackex.watchdog.stopPending"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func isLocationEpisodeOpen() -> Bool { defaults.bool(forKey: Self.key) }
    public func setLocationEpisodeOpen(_ open: Bool) { defaults.set(open, forKey: Self.key) }
    public func isStoppedEpisodeOpen() -> Bool { defaults.bool(forKey: Self.stoppedKey) }
    public func setStoppedEpisodeOpen(_ open: Bool) { defaults.set(open, forKey: Self.stoppedKey) }
    public func isStopPending() -> Bool { defaults.bool(forKey: Self.stopPendingKey) }
    public func setStopPending(_ pending: Bool) { defaults.set(pending, forKey: Self.stopPendingKey) }
}

enum WatchdogGeometry {
    /// Great-circle distance in metres.
    static func distance(_ a: Coordinate, _ b: Coordinate) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * Contract.earthRadiusMetres * asin(min(1, sqrt(h)))
    }
}

/// What the watchdog reads from the engine, in the same main-actor turn as its decision.
public struct WatchdogEngineState: Sendable, Hashable {
    public enum Phase: Sendable, Hashable {
        case idle
        /// Streaming, or draining without a sleep candidate.
        case awake
        /// Draining towards a sleep on an inside candidate: possibly asleep. `sleepingCircles` and
        /// `sleepEvidence` describe the candidate.
        case settling
        case sleeping
    }

    public var phase: Phase
    /// The circles of the current zone sleep (or of the candidate while settling); empty otherwise.
    public var sleepingCircles: [ZoneCircle]
    /// The time of the usable inside fix the current sleep (or candidate) rests on.
    public var sleepEvidence: Date?
    /// The engine's recording generation.
    public var generation: Int
    /// An explicit stop blocks automatic recovery.
    public var stopped: Bool
    /// The engine's current watchdog probe, if one is outstanding.
    public var probe: Int?
    /// The zones the current probe rests on now (the candidate its drain ended with); empty without one.
    public var probeCircles: [ZoneCircle]

    /// Asleep, or about to sleep: a region exit is classified against the zones.
    public var isPossiblyAsleep: Bool { phase == .sleeping || phase == .settling }

    public init(
        phase: Phase, sleepingCircles: [ZoneCircle] = [], sleepEvidence: Date? = nil, generation: Int = 0,
        stopped: Bool = false, probe: Int? = nil, probeCircles: [ZoneCircle] = []
    ) {
        self.phase = phase
        self.sleepingCircles = sleepingCircles
        self.sleepEvidence = sleepEvidence
        self.generation = generation
        self.stopped = stopped
        self.probe = probe
        self.probeCircles = probeCircles
    }
}

/// Where the phone was when a region exit arrived, relative to the sleeping zones.
enum WatchdogExitEvidence: String, Sendable {
    /// Outside every sleeping circle by more than the fix's accuracy.
    case outside
    /// Inside a sleeping circle by at least the fix's accuracy.
    case inside
    /// No fix, a stale fix, or one within its accuracy of a rim.
    case unknown
}
