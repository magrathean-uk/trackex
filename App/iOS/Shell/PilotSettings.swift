import Foundation
import Synchronization
import TrackexCore
import TrackexWatchSync

/// The phone settings the Diagnostics screen sets and every context carries.
struct PilotSettings: Sendable, Equatable {
    static let staleRange = 30...3600
    static let defaultStaleAfterSeconds = 300

    var mode: WatchMode = .a
    var staleAfterSeconds = defaultStaleAfterSeconds
    var testZone: ZoneCircle?
    var configVersion = 1
    /// The protocol phase (1 to 8) last announced on the Diagnostics screen.
    var phase: Int?

    var contextSettings: PhoneContextSettings {
        PhoneContextSettings(
            zones: testZone.map { [$0] } ?? [], mode: mode, staleAfterSeconds: staleAfterSeconds,
            configVersion: configVersion)
    }

    /// Heartbeat period while tracking: a third of the threshold, so two can be lost before the watch
    /// treats the phone as absent.
    var heartbeatSeconds: Int { max(10, staleAfterSeconds / 3) }

    /// Clamps to the contract ranges; nil for a test zone that is not a valid circle.
    static func validZone(latitude: Double, longitude: Double, radius: Double) -> ZoneCircle? {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              Contract.circleRadiusRange.contains(radius) else { return nil }
        return ZoneCircle(centre: Coordinate(latitude: latitude, longitude: longitude), radiusMetres: radius)
    }
}

/// `PilotSettings` in `UserDefaults`, shared with the context closure; every change bumps `configVersion`.
final class PilotSettingsStore: Sendable {
    private enum Key {
        static let mode = "pilot.mode", stale = "pilot.staleAfter", version = "pilot.configVersion"
        static let lat = "pilot.zone.lat", lon = "pilot.zone.lon", radius = "pilot.zone.radius", phase = "pilot.phase"
    }

    nonisolated(unsafe) private let defaults: UserDefaults
    private let state: Mutex<PilotSettings>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var s = PilotSettings()
        s.mode = defaults.string(forKey: Key.mode).flatMap(WatchMode.init(rawValue:)) ?? .a
        let stale = defaults.integer(forKey: Key.stale)
        s.staleAfterSeconds = PilotSettings.staleRange.contains(stale) ? stale : PilotSettings.defaultStaleAfterSeconds
        s.configVersion = max(1, defaults.integer(forKey: Key.version))
        if defaults.object(forKey: Key.lat) != nil {
            s.testZone = PilotSettings.validZone(
                latitude: defaults.double(forKey: Key.lat), longitude: defaults.double(forKey: Key.lon),
                radius: defaults.double(forKey: Key.radius))
        }
        let phase = defaults.integer(forKey: Key.phase)
        s.phase = (1...8).contains(phase) ? phase : nil
        state = Mutex(s)
    }

    var current: PilotSettings { state.withLock { $0 } }

    /// Applies `change`, clamps the threshold, bumps `configVersion` when a context field changed and persists.
    @discardableResult
    func update(_ change: (inout PilotSettings) -> Void) -> PilotSettings {
        state.withLock { s in
            let before = s
            change(&s)
            s.staleAfterSeconds = min(max(s.staleAfterSeconds, PilotSettings.staleRange.lowerBound), PilotSettings.staleRange.upperBound)
            if s.contextSettings != before.contextSettings { s.configVersion = before.configVersion + 1 }
            defaults.set(s.mode.rawValue, forKey: Key.mode)
            defaults.set(s.staleAfterSeconds, forKey: Key.stale)
            defaults.set(s.configVersion, forKey: Key.version)
            if let zone = s.testZone {
                defaults.set(zone.centre.latitude, forKey: Key.lat)
                defaults.set(zone.centre.longitude, forKey: Key.lon)
                defaults.set(zone.radiusMetres, forKey: Key.radius)
            } else {
                for key in [Key.lat, Key.lon, Key.radius] { defaults.removeObject(forKey: key) }
            }
            if let phase = s.phase { defaults.set(phase, forKey: Key.phase) } else { defaults.removeObject(forKey: Key.phase) }
            return s
        }
    }
}
