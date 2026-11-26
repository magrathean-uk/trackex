import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Health whose first anchored query never returns until `release` opens and ignores cancellation, as
/// a stalled `HKAnchoredObjectQuery`; later queries answer at once.
final class StalledQueryHealth: HealthRouteSource, @unchecked Sendable {
    private let inner: FakeHealth
    private let lock = NSLock()
    private var queries = 0
    let entered = Latch()
    let release = Latch()

    init(_ inner: FakeHealth) { self.inner = inner }

    func routes(since anchor: Data?) async throws -> HealthRouteBatch {
        let first = lock.withLock { () -> Bool in
            queries += 1
            return queries == 1
        }
        if first {
            entered.open()
            await release.wait()
        }
        return try await inner.routes(since: anchor)
    }

    func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] { try await inner.points(ofRoute: id) }

    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        try await inner.startBackgroundDelivery(onChange: onChange)
    }
}

/// Cancel is scoped to the run the screen shows and stops only that run.
@Suite struct HealthCancelScopeTests {
    private static let pointsPerRoute = 6

    private func save(_ health: FakeHealth, _ count: Int, from first: Int = 0) {
        for i in first..<(first + count) {
            health.save(UUID(), healthRoute(lat: 20 + Double(i), start: healthStart.addingTimeInterval(Double(i) * 86_400)))
        }
    }

    @Test func aDeliveryQueuedBeforeACancelStillRunsItsOwnQueryBeforeItIsAcknowledged() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        save(health, 10)
        let sink = GatedSink(store.pointSink, holdAt: 2)
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())

        let launch = Task { await coordinator.launch() }
        await sink.entered.wait()
        let received = Latch()
        await coordinator.observeTriggers { if $0 == .backgroundDelivery { received.open() } }
        let acknowledged = Latch()
        let deliver = try #require(health.deliveryHandler)
        deliver { acknowledged.open() }
        await received.wait()
        // The delivery is queued behind run 1; Cancel stops run 1 only.
        await coordinator.cancel(run: 1)
        sink.release.open()
        await acknowledged.wait()

        #expect(try await store.pendingPoints().count == 10 * Self.pointsPerRoute)
        #expect(try await store.healthAnchor() != nil)
        guard case let .imported(cancelled) = await launch.value else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(cancelled.cancelled && cancelled.routesImported == 2)
    }

    @Test func aCancelMeantForAFinishedRunDoesNotStopTheNextRun() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        save(health, 3)
        // Run 1 commits three routes; run 2 is held at its second commit.
        let sink = GatedSink(store.pointSink, holdAt: 5)
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())
        _ = await coordinator.run(.manual)
        save(health, 3, from: 3)

        let second = Task { await coordinator.run(.manual) }
        await sink.entered.wait()
        await coordinator.cancel(run: 1)
        sink.release.open()

        guard case let .imported(report) = await second.value else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(!report.cancelled && report.routesImported == 3 && report.anchorAdvanced)
        #expect(try await store.pendingPoints().count == 6 * Self.pointsPerRoute)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelDuringAStalledRouteQueryEndsTheRunAtOnceAndALaterStartIsNotBlocked() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        save(health, 4)
        let stalled = StalledQueryHealth(health)
        let coordinator = HealthImportCoordinator(
            source: stalled, importer: makeImporter(stalled, store), center: NotificationCenter())
        let log = UpdateLog()
        await coordinator.setProgressHandler { log.add($0) }

        let first = Task { await coordinator.run(.manual) }
        await stalled.entered.wait()
        await coordinator.cancel(run: 1)
        guard case let .imported(cancelled) = await first.value else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(cancelled.cancelled && cancelled.routesImported == 0 && !cancelled.anchorAdvanced)
        #expect(log.all.last == HealthImportUpdate(run: 1, .finished(.imported(cancelled))))

        guard case let .imported(next) = await coordinator.run(.manual) else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(!next.cancelled && next.routesImported == 4 && next.anchorAdvanced)
        // The abandoned query answers late; its result changes nothing.
        stalled.release.open()
        #expect(try await store.pendingPoints().count == 4 * Self.pointsPerRoute)
    }

    @Test func twoTriggersDuringACancelledRunsFinalCommitShareOneFreshQuery() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        save(health, 10)
        let sink = GatedSink(store.pointSink, holdAt: 2)
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())

        let first = Task { await coordinator.run(.manual) }
        await sink.entered.wait()
        await coordinator.cancel(run: 1)
        let seen = CallCounter()
        let both = Latch()
        await coordinator.observeTriggers { _ in
            seen.add()
            if seen.count == 2 { both.open() }
        }
        let manual = Task { await coordinator.run(.manual) }
        let delivery = Task { await coordinator.run(.backgroundDelivery) }
        await both.wait()
        sink.release.open()

        _ = await first.value
        let a = await manual.value
        let b = await delivery.value
        #expect(a == b)
        guard case let .imported(fresh) = a else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(!fresh.cancelled && fresh.routesAlreadyImported == 2 && fresh.routesImported == 8)
        #expect(health.routeQueries == 2)
    }

    @Test func aRunDeferredAfterCommitsReportsWhatItSaved() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        save(health, 10)
        let uploads = CallCounter()
        // Health locks after the third commit; a read started after that fails as inaccessible.
        let sink = CancellingSink(store.pointSink, after: 3) { health.setLocked(true) }
        let importer = HealthRouteImporter(
            source: health, state: store, sink: sink, utcOffsetMinutes: { _ in 60 }, requestUpload: { uploads.add() })
        let coordinator = HealthImportCoordinator(source: health, importer: importer, center: NotificationCenter())

        let outcome = await coordinator.run(.manual)
        guard case let .deferred(report) = outcome else {
            Issue.record("expected a deferred outcome, got \(outcome)")
            return
        }
        #expect(report.routesImported >= 3 && !report.anchorAdvanced)
        #expect(report.stored == report.routesImported * Self.pointsPerRoute)
        #expect(try await store.pendingPoints().count == report.stored)
        #expect(uploads.count == 1)
    }
}
