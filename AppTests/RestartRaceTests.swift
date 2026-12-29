import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexDiagnostics
import TrackexHistory
import TrackexHubClient
import TrackexStore
import TrackexTracking
@testable import Trackex

/// Holds the removal a tap's re-arm waits on until the test releases it.
private final class HeldCentre: WatchdogNotificationCentre {
    private let gate = AsyncStream<Void>.makeStream()
    private let began = Mutex(false)

    var isHolding: Bool { began.withLock { $0 } }

    func release() { gate.continuation.finish() }
    func schedule(_: WatchdogNotification) async {}
    func remove(identifiers _: [String]) async {
        began.withLock { $0 = true }
        for await _ in gate.stream {}
    }
}

private struct NoZoneVault: ZoneSnapshotVault {
    func load() throws -> ZoneSnapshot? { nil }
    func save(_: ZoneSnapshot) throws {}
}

enum RearmPath: CaseIterable, Sendable { case fix, notificationTap }

/// The shell's model over an in-memory store, a synthetic location source and a held notification centre.
@MainActor
private struct Shell {
    let model: AppModel
    let source = EarlySource()
    let centre = HeldCentre()
    let directory: URL

    init(fixWait: Duration) throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        self.directory = directory
        let store = try PhoneStore.inMemory()
        let defaults = freshDefaults()
        let identity = BuildInfo.identity()
        let log = JSONLinesDiagnosticsLog(directory: directory.appendingPathComponent("log"), identity: identity)
        let hub = HubClient(secureStore: InMemorySecureItemStore())
        let outbox = StoreOutbox(store: store, hub: hub, deviceID: "synthetic")
        let history = HistoryStore(hub: hub, store: store, cacheDirectory: directory)
        let routeTiles = RouteTileStore(tiles: hub, hub: hub, store: store, directory: directory)
        let location = CoreLocationSampleSource()
        let watchdog = PhoneWatchdog(centre: centre)
        let sink = store.pointSink(managedInputAcceptance: { nil })
        let engine = PhoneTrackingEngine(
            source: source, sink: sink, zones: store.zoneStore, diagnostics: log,
            state: FileEngineStateStore(url: directory.appendingPathComponent("engine.json")))
        let environment = AppEnvironment(
            build: identity, installID: "synthetic", location: source, pointSink: sink, zoneFilter: ZoneFilter(),
            zones: store.zoneStore, outbox: outbox, deletions: OutboxDeletionCoordinator(store: store, outbox: outbox),
            hub: hub, history: history, watchdog: watchdog, renderer: NoGlowRenderer(), diagnostics: log)
        model = AppModel(services: AppServices(
            environment: environment, store: store, location: location,
            regionMonitor: CoreLocationWatchdogRegionMonitor(), history: history, routeTiles: routeTiles, log: log,
            outbox: outbox, hub: hub, watchdog: watchdog, engine: engine,
            zoneBackup: ZoneBackup(store: store, vault: NoZoneVault()), supportDirectory: directory,
            lastPhonePoint: { nil }, hasLiveFix: { false },
            demo: DemoMode(defaults: defaults, isFresh: { false }, changed: {}, arguments: [])))
        model.rearmSystem = RearmSystem(locationAnswer: { _ in .granted }, permissionCause: { nil }, fixWait: fixWait)
    }

    /// Runs one of the two paths up to the held watchdog call.
    func rearm(_ path: RearmPath) async -> Task<Void, Never> {
        let model = model
        let task = Task { @MainActor in
            switch path {
            case .fix: await model.rearmTracking()
            case .notificationTap:
                await model.handleNotificationTap(reason: WatchdogReason.notRunningWhileMoving.rawValue)
            }
        }
        #expect(await LaunchMigrationTests.eventually { centre.isHolding })
        return task
    }

    var isStalled: Bool {
        if case .stalled = model.trackingEvidence.recovery { true } else { false }
    }

    func end() {
        model.services.engine.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite(.serialized) @MainActor struct RestartRaceTests {
    @Test(arguments: RearmPath.allCases) func aResetDuringTheWatchdogWaitStartsNoStream(path: RearmPath) async throws {
        let shell = try Shell(fixWait: .seconds(1))
        defer { shell.end() }
        let task = await shell.rearm(path)

        shell.model.stopTrackingForReset()
        shell.centre.release()
        await task.value

        #expect(!shell.model.services.engine.isRunning)
        #expect(shell.source.subscriptions == 0)
        #expect(shell.model.trackingEvidence.recovery == .none)
        // A reopened engine would never finish; do not hang the suite on it.
        if !shell.model.services.engine.isRunning { await shell.model.services.engine.finished() }
    }

    /// A fix before the re-arm, or while the watchdog is waited on, belongs to the old recording.
    @Test(arguments: RearmPath.allCases, [false, true])
    func anEarlierFixDoesNotEndTheWait(path: RearmPath, duringTheWait: Bool) async throws {
        let shell = try Shell(fixWait: .seconds(1))
        defer { shell.end() }
        let watchdog = shell.model.services.watchdog
        if !duringTheWait { watchdog.usableFixReceived() }
        let task = await shell.rearm(path)
        if duringTheWait { watchdog.usableFixReceived() }

        shell.centre.release()
        await task.value

        #expect(shell.model.services.engine.isRunning)
        #expect(await LaunchMigrationTests.eventually { shell.isStalled })
        #expect(shell.model.settingsFocusPending == (path == .notificationTap))
    }

    @Test(arguments: RearmPath.allCases) func aFixAfterTheRestartEndsTheWait(path: RearmPath) async throws {
        let shell = try Shell(fixWait: .seconds(1))
        defer { shell.end() }
        let task = await shell.rearm(path)
        shell.centre.release()
        await task.value
        shell.model.services.watchdog.usableFixReceived()

        try await Task.sleep(for: .seconds(2))
        #expect(!shell.isStalled)
        #expect(!shell.model.settingsFocusPending)
    }
}
