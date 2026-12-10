import CoreGraphics
import Foundation
import MagraUI
import SwiftUI
import TrackexCore
import TrackexDiagnostics
import TrackexHistory
import TrackexHubClient
import TrackexStore
import TrackexTracking
import UIKit

/// The iPhone app. `AppServices.make` below builds the `AppEnvironment` (store, outbox, hub client,
/// watchdog, diagnostics) once per process from `didFinishLaunching`; the shell then calls only the
/// feature entries (`launch` and `entry(_:)` through `FeatureHost`).
@main
struct TrackexApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LaunchGate(launcher: ShellLauncher.shared)
                .magraAccent(MagraConfig.accent)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: ShellLauncher.shared.sceneBecameActive()
            case .background: ShellLauncher.shared.model?.sceneEnteredBackground()
            default: break
            }
        }
    }
}

/// The root once the shell is built. Before that the grouped ground, "Updating your history" while an upgrade
/// migrates the store, or a short explanation with a retry when building failed.
private struct LaunchGate: View {
    let launcher: ShellLauncher

    var body: some View {
        if case .erasing = launcher.reset {
            gate { ProgressView("Resetting Trackex…").accessibilityIdentifier("reset.progress") }
        } else if case .failed(let steps) = launcher.reset {
            gate {
                MagraErrorState("Trackex could not finish the reset", message: steps.map(\.rawValue).joined(separator: "\n")) {
                    launcher.retryReset()
                }
            }
        } else if let model = launcher.model {
            RootView(model: model)
                .id(model.environment.installID)
                .onReceive(NotificationCenter.default.publisher(for: WatchEraseJournal.didResolve)) { _ in
                    launcher.refreshWatchEraseNotice()
                }
                .onAppear { launcher.refreshWatchEraseNotice() }
                .alert("Trackex reset", isPresented: Binding(
                    get: { launcher.watchEraseQueued }, set: { if !$0 { launcher.dismissWatchEraseNotice() } }
                )) {
                    Button("OK", role: .cancel) { launcher.dismissWatchEraseNotice() }
                } message: {
                    Text("Your Apple Watch will be erased the next time it connects to Trackex on this iPhone.")
                }
        } else if launcher.updatingHistory {
            gate {
                VStack(spacing: MagraSpace.m) {
                    MagraEmptyState(
                        LaunchGateText.updatingTitle, message: LaunchGateText.updatingDetail, icon: .history)
                    ProgressView().accessibilityLabel("Updating your history")
                }
            }
        } else if launcher.buildFailed {
            gate {
                MagraErrorState(LaunchGateText.title, message: LaunchGateText.detail) { launcher.tryAgain() }
            }
        } else {
            MagraColor.ground.ignoresSafeArea().overlay { ProgressView().accessibilityLabel("Loading Trackex") }
        }
    }

    /// A state card on the grouped ground, in the readable column.
    private func gate<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .magraReadableColumn()
            .padding(.horizontal, MagraSpace.screenPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(MagraColor.ground.ignoresSafeArea())
    }
}

/// What the window says when the services could not be built: true whether the cause is a phone that was
/// not unlocked since a restart, a full disk or a damaged store.
enum LaunchGateText {
    static let title = "trackex could not open its data"
    static let detail = "Tap Try Again. If it keeps failing, free some storage or restart your iPhone, then open trackex again."
    static let retry = "Try Again"
    static let updatingTitle = "Updating your history"
    static let updatingDetail = "This happens once after an update and can take a little while. Recording carries on."
}

/// The concrete services built once per process: the `AppEnvironment` the feature entries receive plus
/// the few concrete handles the shell itself drives (log, outbox, engine). `lastPhonePoint` is where the phone
/// is: its last raw fix seen in this process (stored or not, so inside an excluded zone too), else Core
/// Location's cached last fix, else nil. Never a stored or synthetic point.
@MainActor
struct AppServices {
    let environment: AppEnvironment
    let store: PhoneStore
    let location: CoreLocationSampleSource
    let regionMonitor: CoreLocationWatchdogRegionMonitor
    let history: HistoryStore
    let routeTiles: RouteTileStore
    let log: JSONLinesDiagnosticsLog
    let outbox: StoreOutbox
    let hub: HubClient
    let watchdog: PhoneWatchdog
    let engine: PhoneTrackingEngine
    /// The zone snapshot in the synchronisable Keychain item (DEC-055), restored before anything reads the zones.
    let zoneBackup: ZoneBackup
    let supportDirectory: URL
    let lastPhonePoint: @Sendable () async -> Point?
    /// True once the engine has handed over a real fix in this process (not only a restored state).
    let hasLiveFix: @Sendable () async -> Bool
    /// Sample data (item 12G): "Try with Sample Data" calls `await demo.enter()`.
    let demo: DemoMode

    nonisolated static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Trackex", isDirectory: true)
    }

    /// Where the logs received from the watch are kept (`WatchConnectivityLink`).
    static func watchLogDirectory() -> URL {
        supportDirectory().deletingLastPathComponent().appendingPathComponent("Pilot/watch-logs", isDirectory: true)
    }

    /// The history cache directory under the app's support folder, created with complete file protection so
    /// cached history is unreadable while the device is locked, and left out of device backups.
    nonisolated static func historyCacheDirectory(in root: URL) throws -> URL {
        let directory = root.appendingPathComponent("history-cache", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        try? excludeFromBackup(directory)
        return directory
    }

    /// Creates `directory` if needed and leaves it out of iCloud and computer backups. For derived or
    /// diagnostic data only (logs, cached history, upload bodies), which the app or the hub can rebuild.
    @discardableResult
    /// The location source with the shell's two callbacks: a change of location access, and a
    /// significant-change or visit event that arrives while no recording is running.
    static func locationSource(
        authorizationChanged: @escaping @Sendable (LocationAuthorization) -> Void,
        relaunchEvent: @escaping @Sendable (UnheardLocationEvent) -> Void
    ) -> CoreLocationSampleSource {
        let location = CoreLocationSampleSource()
        location.setAuthorizationChangeHandler(authorizationChanged)
        location.setUnheardEventHandler(relaunchEvent)
        return location
    }

    /// The engine's journal and stay: a protected file, read from the old defaults key until it exists (#143).
    nonisolated static func engineState(in root: URL, defaults: UserDefaults) -> FileEngineStateStore {
        FileEngineStateStore(
            url: root.appendingPathComponent("engine-state.json"), legacy: UserDefaultsEngineStateStore(defaults: defaults))
    }

    nonisolated static func backupExcludedDirectory(_ directory: URL) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? excludeFromBackup(directory)
        return directory
    }

    nonisolated static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// The outbox, sending in process while `InProcessSending` allows it and through a background upload
    /// session otherwise, and nothing while sample data is on.
    static func makeOutbox(
        store: PhoneStore, hub: HubClient, keychain: KeychainStore, installID: String, log: JSONLinesDiagnosticsLog
    ) -> (SampleDataSwitch) -> StoreOutbox {
        let root = supportDirectory()
        let uploader = BackgroundBatchUploader(
            secureStore: keychain, directory: backupExcludedDirectory(root.appendingPathComponent("uploads", isDirectory: true)),
            diagnostics: log)
        return { sampleData in
            StoreOutbox(
                store: store, hub: hub, deviceID: installID, uploader: uploader, diagnostics: log,
                runWithBackgroundTime: { body in try await BackgroundTimeGrant.run(named: "trackex.upload", body) },
                paused: { sampleData.isOn }, sendsInProcess: { await InProcessSending.allowed })
        }
    }

    /// Opens the store, applying any pending migration; `ShellLauncher` calls it off the main actor, since a
    /// large history can take many seconds to migrate after an update. `migrating` is called first when an
    /// existing store has a migration pending. The first thing the build reads or writes: before the first
    /// unlock after a restart it throws, and the attempt leaves nothing behind (the support folder already
    /// exists then; it is created only on a fresh install).
    nonisolated static func openStore(
        in root: URL = supportDirectory(), migrating: () -> Void = {}
    ) throws -> PhoneStore {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("trackex.sqlite").path
        if try PhoneStore.needsMigration(path: path) { migrating() }
        return try PhoneStore(path: path)
    }

    /// Sample data's gate (item 12G): entered only on a fresh phone, never paired, not recording and with
    /// nothing in its store (points, outbox rows, import runs, deletions or zones).
    static func sampleEntryAllowed(
        store: PhoneStore, hub: HubClient, engine: PhoneTrackingEngine
    ) -> @MainActor () async -> Bool {
        { [weak engine] in
            guard let engine, !engine.isRunning else { return false }
            guard case .unpaired = await hub.connectionState() else { return false }
            return (try? await store.holdsNothingRecorded()) == true
        }
    }

    /// The engine's zone gate: shut while sample data is on, so nothing (launch, foreground, watchdog, region
    /// exit or a user start) starts recording then.
    static func recordingGate(
        zonesSettled: @escaping @Sendable () -> Bool, sampleData: SampleDataSwitch
    ) -> @Sendable () -> Bool {
        { !sampleData.isOn && zonesSettled() }
    }

    /// The sample's trips for this process: baked lines at once, Apple Maps routes once `DemoMode` resolved them.
    static let demoRoutes = DemoRouteBook()

    /// The features' environment with every seam sample data affects switched (`DemoMode`), and deletions
    /// announced to every reader (`BroadcastingDeletions`). The import sink stays the store's own: imports cast
    /// it to its preview and undo seams; `ImportRuntime` refuses every import while sample data is on.
    static func switched(
        by sampleData: SampleDataSwitch, routes: DemoRouteBook = demoRoutes, _ base: AppEnvironment
    ) -> AppEnvironment {
        var environment = base
        environment.pointSink = SampleSwitchedSink(real: base.pointSink, sampleData: sampleData)
        environment.zones = SampleSwitchedZones(real: base.zones, sampleData: sampleData)
        environment.outbox = SampleSwitchedOutbox(real: base.outbox, sampleData: sampleData)
        environment.deletions = BroadcastingDeletions(
            base: SampleSwitchedDeletions(real: base.deletions, sampleData: sampleData))
        environment.history = switchedHistory(base.history, sampleData: sampleData, routes: routes)
        environment.routeTiles = base.routeTiles.map { SampleSwitchedRouteTiles(real: $0, sampleData: sampleData) }
        return environment
    }

    /// The history the features read: the owner's, or the in-memory sample while sample data is on.
    static func switchedHistory(
        _ history: any HistoryReading, sampleData: SampleDataSwitch, routes: DemoRouteBook
    ) -> any HistoryReading {
        let sample = DemoHistory(
            today: DemoHistory.today(), utcOffsetMinutes: TimeZone.current.secondsFromGMT() / 60, routes: routes)
        return SampleSwitchedHistory(real: history, sample: sample, sampleData: sampleData)
    }

    /// Builds every service over the opened `store` (`openStore`) and the launch's location source and early
    /// capture (`LaunchLocation`); `lastFix` receives each recorded phone position. Restores the zones first
    /// (DEC-055): a reinstall gets them back before tracking, imports or the watch context can use the empty
    /// list of a fresh store; a fresh install with no snapshot holds them until one arrives or the owner
    /// chooses (DEC-062).
    static func make(
        store: PhoneStore, location: CoreLocationSampleSource, capture: EarlyLocationCapture?,
        defaults: UserDefaults = .standard, lastFix: @escaping @Sendable (Coordinate) async -> Void
    ) -> AppServices {
        let root = supportDirectory()
        let zoneBackup = ZoneRestore.start(store: store, defaults: defaults)
        let identity = BuildInfo.identity()
        let installID = InstallIdentity.load(defaults: defaults)
        let log = JSONLinesDiagnosticsLog(
            directory: backupExcludedDirectory(root.appendingPathComponent("diagnostics", isDirectory: true)),
            identity: identity)
        _ = backupExcludedDirectory(watchLogDirectory())
        let keychain = KeychainStore()
        let hub = HubClient(secureStore: keychain, diagnostics: log)
        // Sample data (DemoMode): read before the outbox and the engine, so a relaunch in sample mode sends and
        // records nothing. `DemoMode` sets it again from the same flag (or the UI tests' argument).
        let sampleData = SampleDataSwitch(isOn: defaults.bool(forKey: DemoMode.key))
        let outbox = makeOutbox(store: store, hub: hub, keychain: keychain, installID: installID, log: log)(sampleData)
        // The history cache is derived data: a folder that cannot be set up must not stop tracking, and the
        // cache copes with a missing folder (it just stays empty), so the build carries on without it.
        let history = HistoryStore(
            hub: hub, store: store,
            cacheDirectory: (try? historyCacheDirectory(in: root))
                ?? backupExcludedDirectory(root.appendingPathComponent("history-cache", isDirectory: true)))
        let managedSink = store.pointSink(managedInputAcceptance: { await hub.inputAcceptance() })
        let sink = FlushingPointSink(base: managedSink, outbox: outbox), zones = store.zoneStore
        let tracking = WatchdogTrackingState(defaults: defaults), regionMonitor = CoreLocationWatchdogRegionMonitor()
        let watchdog = PhoneWatchdog(
            centre: UserNotificationsWatchdogCentre(), episode: UserDefaultsWatchdogEpisodeStore(defaults: defaults),
            regionMonitor: regionMonitor, recentPoint: { tracking.lastRecordedAt },
            engineState: { tracking.engineState }, restart: { tracking.restart($0) }, restoreSleep: tracking.restoreProbedSleep(probe:),
            noteOutside: { tracking.noteOutside(at: $0) }, settled: tracking.settled,
            currentAuthorization: { location.authorization() }, log: log,
            holdTime: { body in try? await BackgroundTimeGrant.run(named: "trackex.watchdog", body) })
        regionMonitor.start { [weak watchdog] event in watchdog?.regionDidExit(event) }
        // UserDefaults serialises reads while onboarding updates the flag on the main actor.
        nonisolated(unsafe) let recordingDefaults = defaults
        let engine = PhoneTrackingEngine(
            source: EarlyCaptureLocationSource(base: location, capture: capture),
            sink: RecordingPointSink(base: sink, seen: { await tracking.noteFix($0) }), zones: zones,
            diagnostics: log, state: engineState(in: root, defaults: defaults), pauseRegion: regionMonitor,
            zonesSettled: recordingGate(
                zonesSettled: { zoneBackup.settled && !ShellRouter.recordingHeld(recordingDefaults) }, sampleData: sampleData))
        followTracking(engine, with: tracking, watchdog: watchdog, lastFix: lastFix)
        regionMonitor.startPause { [weak engine] coordinate in engine?.pauseRegionDidExit(at: coordinate) }
        // `switched` wraps the deletions in `BroadcastingDeletions` and turns route tiles off while sample data is on.
        let routeTiles = RouteTileStore(tiles: hub, hub: hub, store: store, directory: RouteTileStore.defaultDirectory())
        let environment = switched(by: sampleData, AppEnvironment(
            build: identity, installID: installID, location: location, pointSink: sink, zoneFilter: ZoneFilter(), zones: zones,
            outbox: outbox, deletions: OutboxDeletionCoordinator(store: store, outbox: outbox), hub: hub, history: history,
            watchdog: watchdog, renderer: NoGlowRenderer(), diagnostics: log, plainPointSink: managedSink,
            routeTiles: routeTiles))
        return AppServices(
            environment: environment, store: store, location: location, regionMonitor: regionMonitor,
            history: history, routeTiles: routeTiles, log: log, outbox: outbox, hub: hub, watchdog: watchdog, engine: engine,
            zoneBackup: zoneBackup, supportDirectory: root, lastPhonePoint: {
                if let point = await tracking.lastFix { return point }
                return await location.lastKnownPoint()
            }, hasLiveFix: { await tracking.lastFix != nil },
            demo: .shell(defaults: defaults, sampleData: sampleData, isFresh: sampleEntryAllowed(store: store, hub: hub, engine: engine)))
    }

    private static func followTracking(
        _ engine: PhoneTrackingEngine, with tracking: WatchdogTrackingState, watchdog: PhoneWatchdog,
        lastFix: @escaping @Sendable (Coordinate) async -> Void
    ) {
        tracking.engine = engine
        engine.onRecorded = tracking.receipts(watchdog: watchdog, lastFix: lastFix)
        // The pre-armed silent-tracking alert follows the engine: armed while it records movement, taken back
        // when it pauses, sleeps in a zone or is stopped.
        engine.onActivity = { [weak watchdog] activity in watchdog?.trackingActivityChanged(activity) }
        // Every usable fix pushes it, stored or not (an open stay stores nothing within its radius).
        engine.onUsableFix = { [weak watchdog] in watchdog?.usableFixReceived() }
    }
}

/// Whether the outbox may send a batch in process: the app is not in the background, or the engine holds
/// an open location stream, which keeps the process running there. In a zone sleep, or after a background
/// launch for the upload session, the process can be suspended at any moment, so the batch goes to the
/// background session.
@MainActor
enum InProcessSending {
    static var allowed: Bool {
        if UIApplication.shared.applicationState != .background { return true }
        guard let engine = ShellLauncher.shared.model?.services.engine else { return false }
        return engine.isRunning && !engine.isZoneSleeping
    }
}

/// Extra running time from the system (`UIApplication` background task) for work that must not be cut
/// off by a suspension, such as the outbox's in-process sends. The task always ends, when the work
/// finishes or fails, or shortly after the system's time runs out: the expiration handler sets the
/// `BackgroundTimeExpiry` bound around the work, so an upload in flight is handed to the background
/// session, and the task ends once the work returns or `handOverAllowance` has passed.
@MainActor
final class BackgroundTimeGrant {
    /// What the expiration handler leaves the work to hand its batch over (a file write and a task start).
    static let handOverAllowance: Duration = .seconds(1)

    private var identifier: UIBackgroundTaskIdentifier = .invalid

    private func begin(named name: String, expiry: BackgroundTimeExpiry) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated {
                expiry.expire()
                Task { @MainActor in
                    try? await Task.sleep(for: Self.handOverAllowance)
                    self.end()
                }
            }
        }
    }

    private func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }

    nonisolated static func run(named name: String, _ body: @Sendable () async throws -> Void) async throws {
        let expiry = BackgroundTimeExpiry()
        let grant = await MainActor.run {
            let grant = BackgroundTimeGrant()
            grant.begin(named: name, expiry: expiry)
            return grant
        }
        do {
            try await BackgroundTimeExpiry.$current.withValue(expiry) { try await body() }
        } catch {
            await grant.end()
            throw error
        }
        await grant.end()
    }
}
