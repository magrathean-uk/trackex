import CoreGraphics
import Foundation
import SwiftUI
import TrackexCore
import TrackexDiagnostics
import TrackexHistory
import TrackexHubClient
import TrackexStore
import TrackexTracking

/// The iPhone app. `AppServices.make` below builds the `AppEnvironment` (store, outbox, hub client,
/// watchdog, diagnostics) once per process from `didFinishLaunching`; the shell then calls only the
/// feature entries (`launch` and `entry(_:)` through `FeatureHost`).
@main
struct TrackexApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: AppModel.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: AppModel.shared.sceneBecameActive()
            case .background: AppModel.shared.sceneEnteredBackground()
            default: break
            }
        }
    }
}

/// The concrete services built once per process: the `AppEnvironment` the feature entries receive plus
/// the few concrete handles the shell itself drives (log, outbox, engine).
@MainActor
struct AppServices {
    let environment: AppEnvironment
    let log: JSONLinesDiagnosticsLog
    let outbox: StoreOutbox
    let hub: HubClient
    let watchdog: PhoneWatchdog
    let engine: PhoneTrackingEngine
    let supportDirectory: URL

    static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Trackex", isDirectory: true)
    }

    /// The history cache directory under the app's support folder, created with complete file protection so
    /// cached history is unreadable while the device is locked.
    nonisolated static func historyCacheDirectory(in root: URL) throws -> URL {
        let directory = root.appendingPathComponent("history-cache", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        return directory
    }

    /// Builds every service; `lastFix` receives each recorded phone position.
    static func make(defaults: UserDefaults = .standard, lastFix: @escaping @Sendable (Coordinate) async -> Void) throws
        -> AppServices {
        let root = supportDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let identity = BuildInfo.identity()
        let installID = InstallIdentity.load(defaults: defaults)
        let log = JSONLinesDiagnosticsLog(directory: root.appendingPathComponent("diagnostics"), identity: identity)
        let store = try PhoneStore(path: root.appendingPathComponent("trackex.sqlite").path)
        let keychain = KeychainStore()
        let hub = HubClient(secureStore: keychain)
        let uploader = BackgroundBatchUploader(secureStore: keychain, directory: root.appendingPathComponent("uploads"),
                                               diagnostics: log)
        let outbox = StoreOutbox(store: store, hub: hub, deviceID: installID, uploader: uploader, diagnostics: log)
        let history = HistoryStore(hub: hub, store: store, cacheDirectory: try historyCacheDirectory(in: root))
        let deletions = OutboxDeletionCoordinator(store: store, outbox: outbox)
        let sink = FlushingPointSink(base: store.pointSink, outbox: outbox)
        let zones = store.zoneStore
        let location = CoreLocationSampleSource()
        let tracking = WatchdogTrackingState(defaults: defaults)
        let regionMonitor = CoreLocationWatchdogRegionMonitor()
        let watchdog = PhoneWatchdog(
            centre: UserNotificationsWatchdogCentre(), episode: UserDefaultsWatchdogEpisodeStore(defaults: defaults),
            regionMonitor: regionMonitor, recentPoint: { await tracking.lastRecordedAt },
            engineRunning: { await tracking.isRunning }, restart: { await tracking.restart() }, log: log)
        regionMonitor.start { [weak watchdog] event in await watchdog?.regionDidExit(event) }
        let engine = PhoneTrackingEngine(
            source: location, sink: RecordingPointSink(
                base: sink, watchdog: watchdog, lastFix: lastFix, recorded: { await tracking.didRecord($0) }), zones: zones,
            diagnostics: log, state: UserDefaultsEngineStateStore(defaults: defaults))
        tracking.engine = engine
        let environment = AppEnvironment(
            build: identity, installID: installID, location: location, pointSink: sink, zoneFilter: ZoneFilter(), zones: zones,
            outbox: outbox, deletions: deletions, hub: hub, history: history, watchdog: watchdog,
            renderer: NoGlowRenderer(), diagnostics: log)
        return AppServices(
            environment: environment, log: log, outbox: outbox, hub: hub, watchdog: watchdog, engine: engine,
            supportDirectory: root)
    }
}
