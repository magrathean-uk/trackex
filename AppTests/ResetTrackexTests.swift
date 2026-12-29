import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexHubClient
import TrackexStore
import TrackexTracking
import TrackexWatchSync
@testable import Trackex

@Suite @MainActor struct ResetTrackexTests {
    private struct EndAssembly: Error {}

    @Test func normalLaunchDoesNotErase() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = ResetMarker(url: directory.appendingPathComponent("reset.json"))
        let history = directory.appendingPathComponent("history.sqlite")
        do { _ = try PhoneStore(path: history.path) }
        let assembled = Mutex(false)
        let launcher = ShellLauncher(
            openStore: { _ in
                #expect(FileManager.default.fileExists(atPath: history.path))
                return try PhoneStore(path: history.path)
            },
            assemble: { _ in
                assembled.withLock { $0 = true }
                throw EndAssembly()
            },
            marker: marker,
            makeReset: { _, _, _ in
                Issue.record("A launch with no marker created an eraser")
                return ResetTrackex(marker: marker, request: WatchErase()) { _ in nil }
            })

        launcher.start(reason: .user)
        await launcher.opening?.value

        #expect(assembled.withLock { $0 })
        #expect(launcher.reset == nil)
        #expect(try marker.pending() == nil)
    }

    @Test(arguments: [false, true]) func launchResumesAMarkerBeforeOpeningHistory(damaged: Bool) async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = ResetMarker(url: directory.appendingPathComponent("reset.json"))
        let history = directory.appendingPathComponent("history.sqlite")
        do { _ = try PhoneStore(path: history.path) }
        let original = WatchErase()
        if damaged {
            try Data("{".utf8).write(to: marker.url)
        } else {
            try marker.save(original)
        }
        let assembled = Mutex(false)
        let launcher = ShellLauncher(
            openStore: { _ in
                #expect(!FileManager.default.fileExists(atPath: marker.url.path))
                #expect(!FileManager.default.fileExists(atPath: history.path))
                return try PhoneStore(path: history.path)
            },
            assemble: { _ in
                assembled.withLock { $0 = true }
                throw EndAssembly()
            },
            marker: marker,
            makeReset: { model, marker, request in
                #expect(model == nil)
                #expect((request.id == original.id) == !damaged)
                return ResetTrackex(marker: marker, request: request) { step in
                    if step == .stopTracking {
                        #expect(try marker.pending() == request, "the marker was rewritten before erasing")
                    }
                    if step == .eraseFiles { try FileManager.default.removeItem(at: history) }
                    return step == .eraseWatch ? .noWatch : nil
                }
            })

        launcher.start(reason: .user)
        guard case .erasing = launcher.reset else {
            Issue.record("The launch did not resume the reset")
            return
        }
        launcher.build()
        #expect(launcher.opening == nil)
        #expect(await launcher.ready() == nil)
        #expect(await LaunchMigrationTests.eventually { assembled.withLock { $0 } })
        #expect(launcher.reset == nil)
        #expect(try marker.pending() == nil)
    }

    /// Coming back to the app while its data is erased counts nothing: neither now nor for the setup, later.
    @Test func openingTheAppDuringAResetCountsNothing() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = ResetMarker(url: directory.appendingPathComponent("reset.json"))
        try marker.save(WatchErase())
        let (gate, open) = AsyncStream<Void>.makeStream()
        var counted = 0
        let launcher = ShellLauncher(
            openStore: { _ in try PhoneStore.inMemory() }, assemble: { _ in throw EndAssembly() }, marker: marker,
            makeReset: { _, marker, request in
                ResetTrackex(marker: marker, request: request) { step in
                    if step == .eraseFiles { for await _ in gate {} }
                    return step == .eraseWatch ? .noWatch : nil
                }
            },
            countActivation: { counted += 1 })

        launcher.start(reason: .user)
        launcher.sceneBecameActive()
        #expect(launcher.reset != nil && counted == 0)
        open.finish()
        #expect(await LaunchMigrationTests.eventually { launcher.reset == nil })
        #expect(counted == 0, "the end of the reset owes no count")
        launcher.sceneBecameActive()
        #expect(counted == 1)
    }

    @Test func anUnwritableMarkerStopsBeforeErasure() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = directory.appendingPathComponent("history.sqlite")
        try Data([1]).write(to: history)
        let marker = ResetMarker(url: history.appendingPathComponent("reset.json"))
        let reset = ResetTrackex(marker: marker, request: WatchErase()) { step in
            Issue.record("Ran \(step) without saving a marker")
            if step == .eraseFiles { try FileManager.default.removeItem(at: history) }
            return nil
        }

        #expect(await reset.run().failed == [.saveRequest])
        #expect(try Data(contentsOf: history) == Data([1]))
    }

    @Test func offlineResetsKeepTheSupersededCommandsAcrossRelaunch() throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("watch-erase.json")
        let first = WatchErase()
        let second = WatchErase(requestedAt: first.requestedAt.addingTimeInterval(-30))
        try WatchEraseJournal(url: url).queue(first)
        try WatchEraseJournal(url: url).queue(second)
        let journal = WatchEraseJournal(url: url)
        try journal.queue(first)
        #expect(journal.pending() == second.superseding(first))
        try Data([1]).write(to: url)
        #expect(throws: (any Error).self) { try journal.queue(WatchErase()) }
        #expect(try Data(contentsOf: url) == Data([1]))
    }

    @Test func aWatchRefusalKeepsTheCommandPendingAndAllowsTheResetToFinish() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = ResetMarker(url: directory.appendingPathComponent("reset.json"))
        let journalFile = directory.appendingPathComponent("watch-erase.json")
        let journal = WatchEraseJournal(url: journalFile)
        let request = WatchErase()
        let delivery = WatchEraseDelivery(queue: journal.queue) { command in
            #expect(journal.pending() == command)
            return nil
        }
        let reset = ResetTrackex(marker: marker, request: request) { step in
            if step == .eraseWatch { return try await delivery.send(request) }
            return nil
        }

        let result = await reset.run()
        #expect(result.failed.isEmpty)
        #expect(result.watch == .queued)
        #expect(try marker.pending() == nil)

        let reloaded = WatchEraseJournal(url: journalFile)
        #expect(reloaded.pending() == request)
        #expect(!reloaded.allowsTraffic(sentAt: Date()))
        let receipt = WatchErase.Receipt(id: request.id)
        try reloaded.acknowledge(receipt)
        #expect(reloaded.completed(request))
        #expect(reloaded.pending() == nil)
        #expect(!reloaded.allowsTraffic(sentAt: receipt.erasedAt.addingTimeInterval(-1)))
        #expect(!reloaded.allowsTraffic(sentAt: nil))
        #expect(reloaded.allowsTraffic(sentAt: receipt.erasedAt.addingTimeInterval(1)))
    }

    @Test func restoredZonesCannotStartTheEngineBeforeOnboardingFinishes() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "reset-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: ShellRouter.resetRecordingHoldKey)
        let router = ShellRouter(hub: HubClient(secureStore: InMemorySecureItemStore()), defaults: defaults)
        let store = try PhoneStore.inMemory()
        let location = EarlySource()
        nonisolated(unsafe) let recordingDefaults = defaults
        let engine = PhoneTrackingEngine(
            source: location, sink: store.pointSink, zones: store.zoneStore, diagnostics: SilentLog(),
            state: FileEngineStateStore(url: directory.appendingPathComponent("engine.json")),
            zonesSettled: { !ShellRouter.recordingHeld(recordingDefaults) })
        engine.start(launch: .location)
        engine.recover(.foreground)
        #expect(router.recordingHeld)
        #expect(location.subscriptions == 0)

        router.finishOnboarding()
        engine.start(launch: .user)
        #expect(!router.recordingHeld)
        #expect(location.subscriptions == 1)
        engine.stop()
        await engine.finished()
    }

    /// The day's counts tell how much history there was, so the usage queue goes with the history.
    @Test func theEraseTakesTheUsageCountsNotYetSent() throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folders = ResetTrackex.ownedFolders(support: directory.appendingPathComponent("Trackex"))
        let queue = directory.appendingPathComponent("MagratheanTelemetry/usage-trackex.json")
        try FileManager.default.createDirectory(at: queue.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: queue)

        try ResetTrackex.eraseFiles(owned: folders, emptied: [], manager: .default)

        #expect(!FileManager.default.fileExists(atPath: queue.path))
    }

    @Test func confirmationExplainsZoneRestoration() {
        #expect(ResetPreflight(phone: .confirmed(0)).message.contains("Other devices running Trackex can write their zones back"))
    }
}
