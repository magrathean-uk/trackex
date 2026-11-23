import Foundation
import Synchronization

/// Whether an import may run yet (DEC-055, DEC-061): imports wait until the zones are settled, so nothing from a
/// zone is imported on a fresh install before its zones were restored or added. Settled comes from the zone
/// backup (a zone record on this phone, an adopted snapshot, or "No zones to restore", kept in `UserDefaults`);
/// "Import without zones" opens imports alone for this process. Read afresh on every call.
public final class ZoneImportGate: @unchecked Sendable {
    public static let noZonesKey = "import.zones.none-to-restore"

    public enum State: Sendable, Hashable {
        case settled
        /// The zone backup has not been checked yet.
        case restoring
        /// Checked, but no zones are here and the owner has not said there are none.
        case notRestored
    }

    /// The gate predicate.
    public static func state(checked: Bool, settled: Bool, allowedWithoutZones: Bool) -> State {
        if settled || allowedWithoutZones { return .settled }
        return checked ? .notRestored : .restoring
    }

    private let defaults: UserDefaults
    private let checked: @Sendable () -> Bool
    private let settled: @Sendable () -> Bool
    private let noZonesChosen: @Sendable () -> Void
    private let allowedOnce = Mutex(false)

    /// - Parameters:
    ///   - checked: whether the zone backup has been read at least once in this process.
    ///   - settled: the zone backup's settled state (which counts `noZonesKey` itself).
    ///   - noZonesChosen: told after "No zones to restore" is kept, so the backup settles at once.
    public init(
        defaults: UserDefaults, checked: @escaping @Sendable () -> Bool, settled: @escaping @Sendable () -> Bool,
        noZonesChosen: @escaping @Sendable () -> Void = {}
    ) {
        self.defaults = defaults
        self.checked = checked
        self.settled = settled
        self.noZonesChosen = noZonesChosen
    }

    public func state() async -> State {
        Self.state(checked: checked(), settled: settled(), allowedWithoutZones: allowedOnce.withLock { $0 })
    }

    public func zonesSettled() async -> Bool { await state() == .settled }

    /// "No zones to restore": kept, so the gate stays open after a relaunch; settles uploads and the watch too.
    public func confirmNoZones() {
        defaults.set(true, forKey: Self.noZonesKey)
        noZonesChosen()
    }

    /// "Import without zones": opens imports for this process only.
    public func allowWithoutZones() { allowedOnce.withLock { $0 = true } }
}
