import Foundation
import Synchronization
import TrackexCore
import TrackexHubClient
import TrackexImport
import TrackexStore
import UIKit

/// The app's zone backup (DEC-055, DEC-061): every zone record kept in the synchronisable Keychain item
/// `eu.bolyki.trackex.zones` (`KeychainZoneVault`), merged per zone and restored from it after a reinstall.
///
/// `AppServices.make` starts it right after the store opens, before the engine, the feature entries (watch
/// context, imports) or onboarding exist: it reads, merges and writes once, then again on every foreground and
/// every few minutes while the zones are not settled or the last write failed. Only a fresh install is unsettled
/// (DEC-062); until then tracking, the watch context and imports wait, and Home, onboarding and Diagnostics offer
/// "Add zones", "Start without zones" and "No zones to restore" (and, on the card once a zone exists, "Done adding
/// zones"). Saving a zone alone never settles. Uploads never wait.
enum ZoneRestore {
    private static let installed = Mutex<ZoneBackup?>(nil)
    @MainActor private static var foregroundObserver: (any NSObjectProtocol)?
    /// While not settled or not saved, the Keychain is read again this often (and on every foreground).
    static let retrySeconds: TimeInterval = 180

    /// Restores the zones now and keeps the snapshot current from then on; once per process.
    @MainActor static func start(store: PhoneStore, defaults: UserDefaults) -> ZoneBackup {
        if let existing = backup { return existing }
        // UserDefaults is thread-safe; it is only read here.
        nonisolated(unsafe) let kept = defaults
        let backup = ZoneBackup(
            store: store, vault: KeychainZoneVault(),
            noZonesConfirmed: { ZoneImportGate.ownerChose(kept) })
        backup.attach()
        backup.sync()
        backup.startRetrying(every: retrySeconds)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { _ in
            Task.detached { backup.sync() }
        }
        installed.withLock { $0 = backup }
        return backup
    }

    static var backup: ZoneBackup? { installed.withLock { $0 } }

    @MainActor static func stop() {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        let previous = installed.withLock { value in
            defer { value = nil }
            return value
        }
        previous?.stop()
    }

    /// Returns once the zones are settled. Every caller runs after `AppServices.make`, which installs the backup.
    static func settled() async { await backup?.waitUntilSettled() }

    /// The import gate over the backup's settled state.
    static func gate(defaults: UserDefaults) -> ZoneImportGate {
        ZoneImportGate(
            defaults: defaults, checked: { (backup?.status.backup ?? .unknown) != .unknown },
            settled: { backup?.settled ?? false }, noZonesChosen: { backup?.noZonesChosen() })
    }

    /// The Diagnostics lines: the backup state and whether the zones are settled. Never a coordinate.
    static var diagnosticsText: String {
        guard let status = backup?.status else { return "Zone backup: not checked yet" }
        let zones = status.zoneCount == 1 ? "1 zone" : "\(status.zoneCount) zones"
        let backupLine = switch status.backup {
        case .unknown: "not checked yet"
        case .empty: "no zones yet"
        case .saved: "\(zones), saved"
        case let .notSaved(reason): "\(zones), not saved: \(reason); tried again on foreground and every few minutes"
        case .unreadable: "\(zones), backup unreadable; kept until you replace it"
        }
        let settledLine = status.settled ? "" : "\nZones not settled: tracking, watch zones and imports wait"
        let inactive = status.inactiveZoneCount
        let inactiveLine = inactive == 0 ? "" : "\n\(inactive == 1 ? "1 restored zone is" : "\(inactive) restored zones are") "
            + "kept but inactive: centred beyond 84 degrees latitude, where the map cannot hide it"
        return "Zone backup: \(backupLine)\(settledLine)\(inactiveLine)"
    }

    static var backupUnreadable: Bool { backup?.status.backup == .unreadable }

    /// The owner's answer while the zones are restoring: "Start without zones" or "No zones to restore". Kept, so
    /// it holds after a relaunch; tracking, the watch and imports go on at once.
    static func choose(startWithoutZones: Bool, defaults: UserDefaults = .standard) {
        let gate = gate(defaults: defaults)
        if startWithoutZones { gate.startWithoutZones() } else { gate.confirmNoZones() }
    }

    /// "Done adding zones" (N22 fix 3): the owner recreated the zones they want; kept like the other choices.
    static func doneAddingZones(defaults: UserDefaults = .standard) {
        gate(defaults: defaults).doneAddingZones()
    }
}
