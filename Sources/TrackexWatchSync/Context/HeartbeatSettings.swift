import Foundation
import Synchronization
import TrackexCore

/// When the watch counts the phone as absent and how often the phone says it is there: the Diagnostics screen sets the
/// threshold and every context carries it.
public struct HeartbeatSettings: Sendable, Equatable {
    public static let staleRange = 30...3600
    public static let defaultStaleAfterSeconds = 300

    public var staleAfterSeconds = defaultStaleAfterSeconds
    public var configVersion = 1

    public var contextSettings: PhoneContextSettings {
        PhoneContextSettings(
            zones: [], staleAfterSeconds: staleAfterSeconds,
            configVersion: configVersion)
    }

    public init() {}

    /// Heartbeat period while tracking: a third of the threshold, so two can be lost before the watch
    /// treats the phone as absent.
    public var heartbeatSeconds: Int { max(10, staleAfterSeconds / 3) }
}

/// Rebuilds every outgoing context from the live settings, including acknowledgement replies.
/// The version follows the combined configuration, so store edits and settings edits cannot reuse a version,
/// and every rise is persisted, so a relaunch never sends a lower version than one already sent.
final class LivePhoneContext: Sendable {
    private struct State {
        var settings: PhoneContextSettings?
        var version: Int
    }

    private let store: HeartbeatSettingsStore
    private let state: Mutex<State>

    init(store: HeartbeatSettingsStore) {
        self.store = store
        state = Mutex(State(version: store.current.configVersion))
    }

    func rebuild(_ context: PhoneContext) -> PhoneContext {
        state.withLock { held in
            let live = store.current
            var settings = live.contextSettings
            settings.zones = context.zones
            // The signature excludes the two independent publishers' counters.
            settings.configVersion = 0
            if let previous = held.settings, previous != settings { held.version += 1 }
            held.version = max(held.version, live.configVersion)
            if held.version > live.configVersion { store.raiseVersion(to: held.version) }
            held.settings = settings
            return PhoneContext(
                heartbeatAt: context.heartbeatAt, zones: settings.zones,
                staleAfterSeconds: settings.staleAfterSeconds, configVersion: held.version, ack: context.ack)
        }
    }
}

/// `HeartbeatSettings` in `UserDefaults`, shared with the context closure; every change bumps `configVersion`.
public final class HeartbeatSettingsStore: Sendable {
    /// Installed apps already hold these keys; a new name would reset the threshold and let the version go backwards.
    private enum Key {
        static let stale = "pilot.staleAfter", version = "pilot.configVersion"
    }

    nonisolated(unsafe) private let defaults: UserDefaults
    private let state: Mutex<HeartbeatSettings>

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        var s = HeartbeatSettings()
        let stale = defaults.integer(forKey: Key.stale)
        s.staleAfterSeconds = HeartbeatSettings.staleRange.contains(stale) ? stale : HeartbeatSettings.defaultStaleAfterSeconds
        s.configVersion = max(1, defaults.integer(forKey: Key.version))
        state = Mutex(s)
    }

    public var current: HeartbeatSettings { state.withLock { $0 } }

    /// Persists a version the context publisher reached on its own (a zone edit), so it never goes backwards.
    func raiseVersion(to version: Int) {
        state.withLock { s in
            guard version > s.configVersion else { return }
            s.configVersion = version
            defaults.set(version, forKey: Key.version)
        }
    }

    /// Applies `change`, clamps the threshold, bumps `configVersion` when a context field changed and persists.
    @discardableResult
    public func update(_ change: (inout HeartbeatSettings) -> Void) -> HeartbeatSettings {
        state.withLock { s in
            let before = s
            change(&s)
            let range = HeartbeatSettings.staleRange
            s.staleAfterSeconds = min(max(s.staleAfterSeconds, range.lowerBound), range.upperBound)
            if s.contextSettings != before.contextSettings { s.configVersion = before.configVersion + 1 }
            defaults.set(s.staleAfterSeconds, forKey: Key.stale)
            defaults.set(s.configVersion, forKey: Key.version)
            // The retired mechanism switch, test zone and phase marker leave nothing behind in the defaults.
            for key in ["pilot.mode", "pilot.zone.lat", "pilot.zone.lon", "pilot.zone.radius", "pilot.phase"] {
                defaults.removeObject(forKey: key)
            }
            return s
        }
    }
}
