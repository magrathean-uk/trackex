import Foundation
import Synchronization
import TrackexCore
import TrackexHubClient
import TrackexImport
import TrackexStore

/// The app's zone backup (DEC-055): the store's zones kept in the synchronisable Keychain item
/// `eu.bolyki.trackex.zones` (`KeychainZoneVault`) and restored from it after a reinstall.
///
/// `AppServices.make` runs the launch restore synchronously, right after the store opens and before the engine,
/// the feature entries (watch context, imports) or onboarding exist, then follows zone edits. Everything that
/// hands zones on (the watch context) or imports also waits on `restored()`, so it can never act on an empty
/// list that only means "not restored yet".
enum ZoneRestore {
    private static let installed = Mutex<ZoneBackup?>(nil)

    /// Restores the zones now and keeps the snapshot current from then on; once per process.
    static func start(store: PhoneStore) -> ZoneBackup {
        if let existing = installed.withLock({ $0 }) { return existing }
        let backup = ZoneBackup(store: store.zoneStore, vault: KeychainZoneVault())
        backup.restoreAtLaunch()
        backup.follow()
        installed.withLock { $0 = backup }
        return backup
    }

    static var backup: ZoneBackup? { installed.withLock { $0 } }

    /// Returns once the launch restore has run. Every caller runs after `AppServices.make`, which installs it.
    static func restored() async { await backup?.restored() }

    /// The import gate over the store's zones and the launch restore.
    static func gate(zones: any ZoneStoring, defaults: UserDefaults) -> ZoneImportGate {
        ZoneImportGate(
            defaults: defaults, restoreFinished: { backup?.restoreFinished ?? false },
            zones: {
                let count = try await zones.zones().count
                let revision = try (zones as? GRDBZoneStore)?.revision() ?? 0
                return (revision: revision, count: count)
            })
    }

    /// The Diagnostics line: "Zone backup: revision N, saved", or what went wrong. Never a coordinate.
    static var diagnosticsText: String {
        switch backup?.status ?? .notRestored {
        case .notRestored: "Zone backup: not restored yet"
        case .empty: "Zone backup: no zones yet"
        case let .saved(revision): "Zone backup: revision \(revision), saved"
        case let .failed(revision, reason): "Zone backup: revision \(revision), \(reason); retried at the next change or launch"
        }
    }
}
