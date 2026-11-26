import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Holds the `count`th commit after the store has taken it, until `release` opens: a run still committing.
final class GatedSink: PointSink, @unchecked Sendable {
    private let inner: any PointSink
    private let lock = NSLock()
    private var commits = 0
    private let count: Int
    let entered = Latch()
    let release = Latch()

    init(_ inner: any PointSink, holdAt count: Int) {
        self.inner = inner
        self.count = count
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await inner.commit(points, origin: origin, endOfStream: endOfStream)
        let reached = lock.withLock { () -> Bool in
            commits += 1
            return commits == count
        }
        if reached {
            entered.open()
            await release.wait()
        }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await inner.ackedSeq(installID: installID) }
}

/// Route reads that never return until `stall` opens, except for `fast` routes, and ignore cancellation.
final class StallingHealth: HealthRouteSource, @unchecked Sendable {
    private let inner: FakeHealth
    private let fast: Set<UUID>
    let stall = Latch()

    init(_ inner: FakeHealth, fast: Set<UUID>) {
        self.inner = inner
        self.fast = fast
    }

    func routes(since anchor: Data?) async throws -> HealthRouteBatch { try await inner.routes(since: anchor) }

    func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] {
        if !fast.contains(id) { await stall.wait() }
        return try await inner.points(ofRoute: id)
    }

    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        try await inner.startBackgroundDelivery(onChange: onChange)
    }
}

/// The phone store, except that recording a route as imported runs `beforeFailing` and then fails.
final class FailingRecordState: HealthImportStateStoring, @unchecked Sendable {
    private let inner: PhoneStore
    var beforeFailing: @Sendable () async -> Void = {}

    init(_ inner: PhoneStore) { self.inner = inner }

    func healthAnchor() async throws -> Data? { try await inner.healthAnchor() }
    func setHealthAnchor(_ anchor: Data) async throws { try await inner.setHealthAnchor(anchor) }
    func isRouteImported(_ uuid: UUID) async throws -> Bool { try await inner.isRouteImported(uuid) }
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        await beforeFailing()
        throw HealthImportError.readFailed("record failed")
    }
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func add() { lock.withLock { calls += 1 } }
}

@Suite struct HealthCancelRaceTests {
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

    @Test func aStartWhileACancelledRunIsStillCommittingRunsAFreshImportAfterIt() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(10)
        let sink = GatedSink(store.pointSink, holdAt: 2)
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())

        let first = Task { await coordinator.run(.manual) }
        await sink.entered.wait()
        await coordinator.cancel()
        let received = Latch()
        await coordinator.observeTriggers { _ in received.open() }
        let second = Task { await coordinator.run(.manual) }
        await received.wait()
        sink.release.open()

        guard case let .imported(cancelled) = await first.value, case let .imported(fresh) = await second.value else {
            Issue.record("expected two imported outcomes")
            return
        }
        #expect(cancelled.cancelled && cancelled.routesImported == 2)
        #expect(!fresh.cancelled && fresh.anchorAdvanced)
        #expect(fresh.routesAlreadyImported == 2 && fresh.routesImported == 8)
        #expect(try await store.pendingPoints().count == 10 * Self.pointsPerRoute)
    }

    @Test func aDeliveryWhileACancelledRunIsStillCommittingIsAcknowledgedOnlyAfterItsOwnImport() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(10)
        let sink = GatedSink(store.pointSink, holdAt: 2)
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store, sink: sink), center: NotificationCenter())

        let launch = Task { await coordinator.launch() }
        await sink.entered.wait()
        await coordinator.cancel()
        let received = Latch()
        await coordinator.observeTriggers { if $0 == .backgroundDelivery { received.open() } }
        let acknowledged = Latch()
        let deliver = try #require(health.deliveryHandler)
        deliver { acknowledged.open() }
        await received.wait()
        sink.release.open()
        await acknowledged.wait()

        // By the time the delivery is acknowledged, its own query has run and imported the rest.
        #expect(try await store.pendingPoints().count == 10 * Self.pointsPerRoute)
        #expect(try await store.healthAnchor() != nil)
        guard case let .imported(cancelled) = await launch.value else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(cancelled.cancelled && cancelled.routesImported == 2)
    }

    @Test func aCancelDuringFirstTimeSetupCancelsThePendingStart() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(3)
        let hold = (entered: Latch(), release: Latch())
        health.registrationHold = hold
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter())

        let launch = Task { await coordinator.launch() }
        await hold.entered.wait()
        await coordinator.cancel()
        hold.release.open()

        guard case let .imported(report) = await launch.value else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(report.cancelled && report.routesImported == 0)
        #expect(health.pointReads.isEmpty)
        #expect(try await store.pendingPoints().isEmpty)
        // The cancel ends with the start it stopped: the next run imports everything.
        guard case let .imported(next) = await coordinator.run(.manual) else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(!next.cancelled && next.routesImported == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelReturnsOnceTheCurrentCommitIsDoneWithoutWaitingForOutstandingReads() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = seeded(10)
        let stalling = StallingHealth(health, fast: [ids[0]])
        let box = CoordinatorBox()
        let sink = CancellingSink(store.pointSink, after: 1) { await box.coordinator?.cancel() }
        let coordinator = HealthImportCoordinator(
            source: stalling, importer: makeImporter(stalling, store, sink: sink), center: NotificationCenter())
        box.coordinator = coordinator
        let log = UpdateLog()
        await coordinator.setProgressHandler { log.add($0) }

        let outcome = await coordinator.run(.manual)
        stalling.stall.open()
        guard case let .imported(report) = outcome else {
            Issue.record("expected an imported outcome")
            return
        }
        #expect(report.cancelled && report.routesImported == 1 && !report.anchorAdvanced)
        #expect(log.all.last?.run == 1 && log.all.last?.finished == true)
        #expect(try await store.pendingPoints().count == Self.pointsPerRoute)
    }

    @Test func anErrorAfterACommitIsReportedWithTheTrueCountsAndTheUploadIsRequested() async throws {
        let store = try PhoneStore.inMemory()
        let (health, _) = seeded(3)
        let state = FailingRecordState(store)
        let uploads = CallCounter()
        let importer = HealthRouteImporter(
            source: health, state: state, sink: store.pointSink, utcOffsetMinutes: { _ in 60 },
            requestUpload: { uploads.add() })
        let coordinator = HealthImportCoordinator(source: health, importer: importer, center: NotificationCenter())
        // The cancel arrives after the store took the route and before the error is handled.
        state.beforeFailing = { await coordinator.cancel() }

        let outcome = await coordinator.run(.manual)
        guard case let .failed(message, report) = outcome else {
            Issue.record("expected a failed outcome, got \(outcome)")
            return
        }
        #expect(message == HealthImportError.readFailed("record failed").localizedDescription)
        #expect(!report.cancelled && report.routesImported == 1 && report.stored == Self.pointsPerRoute)
        #expect(uploads.count == 1)
        #expect(try await store.pendingPoints().count == Self.pointsPerRoute)
    }
}
