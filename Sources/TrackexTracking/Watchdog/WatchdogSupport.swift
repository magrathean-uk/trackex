import Foundation
import Synchronization
import TrackexCore

/// The only notification identifiers trackex schedules (interface 9).
public enum WatchdogIdentifiers {
    /// The Location off or downgraded alert, delivered at once.
    public static let locationAlert = "trackex.watchdog.location"
    /// The leave-circle trigger for the app not running while G moves.
    public static let leaveCircle = "trackex.watchdog.leave"
    public static let all: Set<String> = [locationAlert, leaveCircle]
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
    /// Fires once when the device leaves the circle.
    case leavingCircle(ZoneCircle)
}

public struct WatchdogNotification: Sendable, Hashable {
    public var identifier: String
    public var reason: WatchdogReason
    public var title: String
    public var body: String
    public var trigger: WatchdogTrigger

    public init(identifier: String, reason: WatchdogReason, title: String, body: String, trigger: WatchdogTrigger) {
        self.identifier = identifier
        self.reason = reason
        self.title = title
        self.body = body
        self.trigger = trigger
    }
}

/// UserNotifications behind a protocol. Scheduling an identifier that is pending replaces it.
public protocol WatchdogNotificationCentre: Sendable {
    func schedule(_ notification: WatchdogNotification) async
    /// Removes pending and delivered notifications with these identifiers.
    func remove(identifiers: [String]) async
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

/// Whether the Location alert's episode is open. It outlives the process, so a later launch in the same episode
/// does not alert again, and a later launch with Location restored can remove the stale alert.
public protocol WatchdogEpisodeStore: Sendable {
    func isLocationEpisodeOpen() -> Bool
    func setLocationEpisodeOpen(_ open: Bool)
}

/// Process-lifetime store, the default for tests; the app passes `UserDefaultsWatchdogEpisodeStore`.
public final class InMemoryWatchdogEpisodeStore: WatchdogEpisodeStore {
    private let value = Mutex(false)
    public init() {}
    public func isLocationEpisodeOpen() -> Bool { value.withLock { $0 } }
    public func setLocationEpisodeOpen(_ open: Bool) { value.withLock { $0 = open } }
}

/// Persists the episode in `UserDefaults` (a Bool, no coordinates).
public struct UserDefaultsWatchdogEpisodeStore: WatchdogEpisodeStore {
    nonisolated(unsafe) private let defaults: UserDefaults
    private static let key = "trackex.watchdog.locationEpisodeOpen"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func isLocationEpisodeOpen() -> Bool { defaults.bool(forKey: Self.key) }
    public func setLocationEpisodeOpen(_ open: Bool) { defaults.set(open, forKey: Self.key) }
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
