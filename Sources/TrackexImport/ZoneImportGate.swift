import Foundation

/// Whether an import may run yet (DEC-055, DEC-062): on a fresh install imports wait until the zones are settled,
/// so nothing from a zone is imported before its zones were restored or added. Settled comes from the zone backup
/// (an upgraded store, an adopted snapshot, or the owner's choice). The three choices, "Start without zones",
/// "No zones to restore" and "Done adding zones", are kept in `UserDefaults` and settle tracking and the watch
/// too; saving a zone alone does not. Read afresh on every call.
public final class ZoneImportGate: @unchecked Sendable {
    public static let noZonesKey = "import.zones.none-to-restore"
    public static let startWithoutZonesKey = "zones.start-without-zones"
    public static let doneAddingZonesKey = "zones.done-adding-zones"

    public enum State: Sendable, Hashable {
        case settled
        /// The zone backup has not been checked yet.
        case restoring
        /// Checked, but no zones are here and the owner has not chosen.
        case notRestored
    }

    /// Whether the owner chose "Start without zones", "No zones to restore" or "Done adding zones".
    public static func ownerChose(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: noZonesKey) || defaults.bool(forKey: startWithoutZonesKey)
            || defaults.bool(forKey: doneAddingZonesKey)
    }

    /// The gate predicate.
    public static func state(checked: Bool, settled: Bool) -> State {
        if settled { return .settled }
        return checked ? .notRestored : .restoring
    }

    private let defaults: UserDefaults
    private let checked: @Sendable () -> Bool
    private let settled: @Sendable () -> Bool
    private let noZonesChosen: @Sendable () -> Void

    /// - Parameters:
    ///   - checked: whether the zone backup has been read at least once in this process.
    ///   - settled: the zone backup's settled state (which counts the owner's choice itself).
    ///   - noZonesChosen: told after a choice is kept, so the backup settles at once.
    public init(
        defaults: UserDefaults, checked: @escaping @Sendable () -> Bool, settled: @escaping @Sendable () -> Bool,
        noZonesChosen: @escaping @Sendable () -> Void = {}
    ) {
        self.defaults = defaults
        self.checked = checked
        self.settled = settled
        self.noZonesChosen = noZonesChosen
    }

    public func state() async -> State { Self.state(checked: checked(), settled: settled()) }

    public func zonesSettled() async -> Bool { await state() == .settled }

    /// "No zones to restore": kept, so the gate stays open after a relaunch; settles tracking and the watch too.
    public func confirmNoZones() {
        defaults.set(true, forKey: Self.noZonesKey)
        noZonesChosen()
    }

    /// "Start without zones": kept like "No zones to restore"; zones that arrive later are still adopted.
    public func startWithoutZones() {
        defaults.set(true, forKey: Self.startWithoutZonesKey)
        noZonesChosen()
    }

    /// "Done adding zones", offered once the owner added at least one zone while restoring: kept like the others.
    public func doneAddingZones() {
        defaults.set(true, forKey: Self.doneAddingZonesKey)
        noZonesChosen()
    }
}
