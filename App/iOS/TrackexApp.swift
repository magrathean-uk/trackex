import CoreGraphics
import Foundation
import SwiftUI
import TrackexCore
import TrackexDiagnostics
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
        let uploader = BackgroundBatchUploader(secureStore: keychain, directory: root.appendingPathComponent("uploads"))
        let outbox = StoreOutbox(store: store, hub: hub, deviceID: installID, uploader: uploader)
        let deletions = OutboxDeletionCoordinator(store: store, outbox: outbox)
        let sink = FlushingPointSink(base: store.pointSink, outbox: outbox)
        let zones = store.zoneStore
        let location = CoreLocationSampleSource()
        let watchdog = PhoneWatchdog(
            centre: UserNotificationsWatchdogCentre(), episode: UserDefaultsWatchdogEpisodeStore(defaults: defaults), log: log)
        let engine = PhoneTrackingEngine(
            source: location, sink: RecordingPointSink(base: sink, watchdog: watchdog, lastFix: lastFix), zones: zones,
            diagnostics: log, state: UserDefaultsEngineStateStore(defaults: defaults))
        let environment = AppEnvironment(
            build: identity, installID: installID, location: location, pointSink: sink, zoneFilter: ZoneFilter(), zones: zones,
            outbox: outbox, deletions: deletions, hub: hub, history: UnavailableHistory(), watchdog: watchdog,
            renderer: NoGlowRenderer(), diagnostics: log)
        return AppServices(
            environment: environment, log: log, outbox: outbox, hub: hub, watchdog: watchdog, engine: engine,
            supportDirectory: root)
    }
}
