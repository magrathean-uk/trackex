import Foundation
import Synchronization
import TrackexCore
import TrackexWatchSync

/// The phone settings the Diagnostics screen sets and every context carries.
struct PilotSettings: Sendable, Equatable {
    static let staleRange = 30...3600
    static let defaultStaleAfterSeconds = 300

    var staleAfterSeconds = defaultStaleAfterSeconds
    var configVersion = 1
    /// The protocol phase (1 to 8) last announced on the Diagnostics screen.
    var phase: Int?

    var contextSettings: PhoneContextSettings {
        PhoneContextSettings(
            zones: [], staleAfterSeconds: staleAfterSeconds,
            configVersion: configVersion)
    }

    /// Heartbeat period while tracking: a third of the threshold, so two can be lost before the watch
    /// treats the phone as absent.
    var heartbeatSeconds: Int { max(10, staleAfterSeconds / 3) }
}

/// Rebuilds every outgoing context from the live pilot controls, including acknowledgement replies.
/// The version follows the combined configuration, so store edits and pilot edits cannot reuse a version,
/// and every rise is persisted, so a relaunch never sends a lower version than one already sent.
final class LivePilotContext: Sendable {
    private struct State {
        var settings: PhoneContextSettings?
        var version: Int
    }

    private let store: PilotSettingsStore
    private let state: Mutex<State>

    init(store: PilotSettingsStore) {
        self.store = store
        state = Mutex(State(version: store.current.configVersion))
    }

    func rebuild(_ context: PhoneContext) -> PhoneContext {
        state.withLock { held in
            let pilot = store.current
            var settings = pilot.contextSettings
            settings.zones = context.zones
            // The signature excludes the two independent publishers' counters.
            settings.configVersion = 0
            if let previous = held.settings, previous != settings { held.version += 1 }
            held.version = max(held.version, pilot.configVersion)
            if held.version > pilot.configVersion { store.raiseVersion(to: held.version) }
            held.settings = settings
            return PhoneContext(
                heartbeatAt: context.heartbeatAt, zones: settings.zones,
                staleAfterSeconds: settings.staleAfterSeconds, configVersion: held.version, ack: context.ack)
        }
    }
}

/// `PilotSettings` in `UserDefaults`, shared with the context closure; every change bumps `configVersion`.
final class PilotSettingsStore: Sendable {
    private enum Key {
        static let stale = "pilot.staleAfter", version = "pilot.configVersion", phase = "pilot.phase"
    }

    nonisolated(unsafe) private let defaults: UserDefaults
    private let state: Mutex<PilotSettings>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var s = PilotSettings()
        let stale = defaults.integer(forKey: Key.stale)
        s.staleAfterSeconds = PilotSettings.staleRange.contains(stale) ? stale : PilotSettings.defaultStaleAfterSeconds
        s.configVersion = max(1, defaults.integer(forKey: Key.version))
        let phase = defaults.integer(forKey: Key.phase)
        s.phase = (1...8).contains(phase) ? phase : nil
        state = Mutex(s)
    }

    var current: PilotSettings { state.withLock { $0 } }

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
    func update(_ change: (inout PilotSettings) -> Void) -> PilotSettings {
        state.withLock { s in
            let before = s
            change(&s)
            s.staleAfterSeconds = min(max(s.staleAfterSeconds, PilotSettings.staleRange.lowerBound), PilotSettings.staleRange.upperBound)
            if s.contextSettings != before.contextSettings { s.configVersion = before.configVersion + 1 }
            defaults.set(s.staleAfterSeconds, forKey: Key.stale)
            defaults.set(s.configVersion, forKey: Key.version)
            // The retired mechanism switch and test zone leave nothing behind in the defaults.
            for key in ["pilot.mode", "pilot.zone.lat", "pilot.zone.lon", "pilot.zone.radius"] { defaults.removeObject(forKey: key) }
            if let phase = s.phase { defaults.set(phase, forKey: Key.phase) } else { defaults.removeObject(forKey: Key.phase) }
            return s
        }
    }
}
