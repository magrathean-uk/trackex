import Foundation
import Synchronization

/// Whether an import may run yet (DEC-055): imports wait until the zones are settled, so nothing from a zone
/// is imported on a fresh install before its zones were restored or added. Settled means the launch restore
/// has run and the store holds zones or ever held one (revision above 0), or the owner said there are none
/// to restore (kept in `UserDefaults`) or chose to import without zones in this process.
public final class ZoneImportGate: @unchecked Sendable {
    public static let noZonesKey = "import.zones.none-to-restore"

    public enum State: Sendable, Hashable {
        case settled
        /// The launch restore has not run yet.
        case restoring
        /// Restored, but no zones are here and the owner has not said there are none.
        case notRestored
    }

    /// The gate predicate.
    public static func state(restoreFinished: Bool, revision: Int, zoneCount: Int, noZonesConfirmed: Bool) -> State {
        guard restoreFinished else { return .restoring }
        return revision > 0 || zoneCount > 0 || noZonesConfirmed ? .settled : .notRestored
    }

    private let defaults: UserDefaults
    private let restoreFinished: @Sendable () -> Bool
    private let zones: @Sendable () async throws -> (revision: Int, count: Int)
    private let allowedOnce = Mutex(false)

    /// `zones` reads the store's zone revision and zone count.
    public init(
        defaults: UserDefaults, restoreFinished: @escaping @Sendable () -> Bool,
        zones: @escaping @Sendable () async throws -> (revision: Int, count: Int)
    ) {
        self.defaults = defaults
        self.restoreFinished = restoreFinished
        self.zones = zones
    }

    public func state() async -> State {
        let finished = restoreFinished()
        guard finished else { return .restoring }
        let confirmed = defaults.bool(forKey: Self.noZonesKey) || allowedOnce.withLock { $0 }
        // A store that cannot be read counts as holding no zones, so the gate stays shut.
        let read = (try? await zones()) ?? (revision: 0, count: 0)
        return Self.state(restoreFinished: finished, revision: read.revision, zoneCount: read.count, noZonesConfirmed: confirmed)
    }

    public func zonesSettled() async -> Bool { await state() == .settled }

    /// "No zones to restore": kept, so the gate stays open after a relaunch.
    public func confirmNoZones() { defaults.set(true, forKey: Self.noZonesKey) }

    /// "Import without zones": opens the gate for this process only.
    public func allowWithoutZones() { allowedOnce.withLock { $0 = true } }
}
