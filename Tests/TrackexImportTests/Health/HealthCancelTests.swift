import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Runs `afterCommit` once the `count`th route has been committed, as a cancel arriving mid-batch.
final class CancellingSink: PointSink, @unchecked Sendable {
    private let inner: any PointSink
    private let lock = NSLock()
    private var commits = 0
    private let count: Int
    private let afterCommit: @Sendable () async -> Void

    init(_ inner: any PointSink, after count: Int, _ afterCommit: @escaping @Sendable () async -> Void) {
        self.inner = inner
        self.count = count
        self.afterCommit = afterCommit
    }

    var committed: Int { lock.withLock { commits } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await inner.commit(points, origin: origin, endOfStream: endOfStream)
        let reached = lock.withLock { () -> Bool in
            commits += 1
            return commits == count
        }
        if reached { await afterCommit() }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await inner.ackedSeq(installID: installID) }
}

final class CoordinatorBox: @unchecked Sendable {
    var coordinator: HealthImportCoordinator?
}

@Suite struct HealthCancelTests {
    private static let pointsPerRoute = 6

    private func seeded(_ routes: Int) -> (FakeHealth, [UUID]) {
        let health = FakeHealth()
        var ids: [UUID] = []
        for i in 0..<routes {
            let id = UUID()
            ids.append(id)
            health.save(id, healthRoute(lat: 20 + Double(i), start: healthStart.addingTimeInterval(Double(i) * 86_400)))
        }
        return (health, ids)
    }

    @Test func aCancelMidBatchKeepsWholeRoutesAndCountsThem() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = seeded(10)
        let box = CoordinatorBox()
        let sink = CancellingSink(store.pointSink, after: 3) { await box.coordinator?.cancel() }
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())
        box.coordinator = coordinator

        guard case let .imported(report) = await coordinator.run(.manual) else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(report.cancelled)
        #expect(report.routesImported == 3 && sink.committed == 3)
        #expect(report.stored == 3 * Self.pointsPerRoute && !report.anchorAdvanced)
        // Store and outbox: whole routes only, exactly the counted ones recorded as imported.
        #expect(try await store.pendingPoints().count == 3 * Self.pointsPerRoute)
        var recorded = 0
        for id in ids where try await store.isRouteImported(id) { recorded += 1 }
        #expect(recorded == 3)
    }

    @Test func aLaterRunFinishesTheRestWithNoDuplicates() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(10)
        let box = CoordinatorBox()
        let sink = CancellingSink(store.pointSink, after: 4) { await box.coordinator?.cancel() }
        let cancelling = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())
        box.coordinator = cancelling
        _ = await cancelling.run(.manual)

        let resumed = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter())
        guard case let .imported(report) = await resumed.run(.manual) else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(!report.cancelled && report.anchorAdvanced)
        #expect(report.routesAlreadyImported == 4 && report.routesImported == 6 && report.duplicates == 0)
        #expect(try await store.pendingPoints().count == 10 * Self.pointsPerRoute)
    }

    @Test func cancellingWhenNothingRunsDoesNothing() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(2)
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter())
        await coordinator.cancel()
        guard case let .imported(report) = await coordinator.run(.manual) else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(!report.cancelled && report.routesImported == 2)
    }

    @Test func aCancelledRunSendsAFinishedUpdateAndQueuedRerunsDoNotStart() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(5)
        let box = CoordinatorBox()
        let sink = CancellingSink(store.pointSink, after: 2) { await box.coordinator?.cancel() }
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())
        box.coordinator = coordinator
        let log = UpdateLog()
        await coordinator.setProgressHandler { log.add($0) }
        _ = await coordinator.run(.manual)
        #expect(log.all.last?.run == 1 && log.all.last?.finished == true)
        #expect(log.all.filter(\.finished).count == 1)
    }

    /// Whatever started it, a cancelled run's finished update carries its report, so the Import screen
    /// can show how much it saved.
    @Test(arguments: [HealthImportTrigger.launch, .backgroundDelivery, .protectedDataAvailable, .manual])
    func aCancelledRunReportsItsCountsInItsFinishedUpdate(trigger: HealthImportTrigger) async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(6)
        let box = CoordinatorBox()
        let sink = CancellingSink(store.pointSink, after: 3) { await box.coordinator?.cancel() }
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())
        box.coordinator = coordinator
        let log = UpdateLog()
        await coordinator.setProgressHandler { log.add($0) }
        _ = await coordinator.run(trigger)
        guard case let .imported(report) = log.all.last?.outcome else {
            Issue.record("expected an imported outcome in the finished update")
            return
        }
        #expect(report.cancelled && report.routesImported == 3 && report.stored == 3 * Self.pointsPerRoute)
    }
}
