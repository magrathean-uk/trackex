import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

final class UpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [HealthImportUpdate] = []
    var all: [HealthImportUpdate] { lock.withLock { stored } }
    func add(_ update: HealthImportUpdate) { lock.withLock { stored.append(update) } }
}

@Suite struct HealthProgressTests {
    static func step(_ run: Int, _ done: Int, of total: Int = 10) -> HealthImportUpdate {
        HealthImportUpdate(run: run, progress: HealthImportProgress(done: done, total: total, pointsRead: done * 5))
    }

    @Test func aFinishedRunClearsTheBarAndLateStepsOfItAreIgnored() {
        var tracker = HealthProgressTracker()
        tracker.apply(Self.step(1, 3))
        #expect(tracker.shown?.done == 3)
        tracker.apply(HealthImportUpdate(run: 1, finished: true))
        #expect(tracker.shown == nil)
        // A step of the finished run that hops to the main actor after its end shows nothing.
        tracker.apply(Self.step(1, 4))
        #expect(tracker.shown == nil)
        tracker.apply(Self.step(2, 1))
        #expect(tracker.shown?.done == 1)
    }

    @Test func everyFinishedRunIsCountedWhateverStartedIt() async throws {
        var tracker = HealthProgressTracker()
        #expect(tracker.finishedRuns == 0)
        tracker.apply(Self.step(1, 3))
        #expect(tracker.finishedRuns == 0)
        tracker.apply(HealthImportUpdate(run: 1, finished: true))
        tracker.apply(HealthImportUpdate(run: 2, finished: true))
        #expect(tracker.finishedRuns == 2)

        // A launch run (no screen involved) reaches a handler as a finished update, so it is counted.
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        let log = UpdateLog()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter())
        await coordinator.setProgressHandler { log.add($0) }
        await coordinator.launch()
        var launched = HealthProgressTracker()
        for update in log.all { launched.apply(update) }
        #expect(launched.finishedRuns == 1)
    }

    @Test func stepsNeverGoBackWithinARunAndAnOlderRunNeverReplacesANewerOne() {
        var tracker = HealthProgressTracker()
        tracker.apply(Self.step(2, 5))
        tracker.apply(Self.step(2, 4))
        #expect(tracker.shown?.done == 5)
        tracker.apply(Self.step(1, 9))
        #expect(tracker.shown?.done == 5)
        // The older run finishing does not clear the newer run's bar.
        tracker.apply(HealthImportUpdate(run: 1, finished: true))
        #expect(tracker.shown?.done == 5)
        tracker.apply(Self.step(2, 10))
        #expect(tracker.shown == nil)
    }

    @Test func deferredAndFailedRunsSendAFinishedUpdate() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        health.setLocked(true)
        let log = UpdateLog()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter())
        await coordinator.setProgressHandler { log.add($0) }
        #expect(await coordinator.run(.manual) == .deferred)
        #expect(log.all == [HealthImportUpdate(run: 1, finished: true)])

        health.setLocked(false)
        let failing = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: FlakySink(store.pointSink, failFirst: 1)),
            center: NotificationCenter())
        let failLog = UpdateLog()
        await failing.setProgressHandler { failLog.add($0) }
        guard case .failed = await failing.run(.manual) else {
            Issue.record("expected a failed outcome")
            return
        }
        var tracker = HealthProgressTracker()
        for update in failLog.all { tracker.apply(update) }
        #expect(failLog.all.last == HealthImportUpdate(run: 1, finished: true))
        #expect(tracker.shown == nil)
    }

    @Test func aHandlerSetBeforeLaunchSeesTheFirstRunFromItsStart() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        health.save(UUID(), healthRoute(lat: 21, start: healthStart.addingTimeInterval(86_400)))
        let log = UpdateLog()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter())
        await coordinator.setProgressHandler { log.add($0) }
        await coordinator.launch()
        let steps = log.all.compactMap(\.progress)
        #expect(steps.map(\.done) == [0, 1, 2] && steps.allSatisfy { $0.total == 2 })
        #expect(log.all.last == HealthImportUpdate(run: 1, finished: true))
    }
}
