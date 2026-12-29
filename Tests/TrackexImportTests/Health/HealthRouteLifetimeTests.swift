import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Stands in for a Health workout route object.
private final class SyntheticRoute {}

/// `FakeHealth` keeping route objects as the real source does: a route can be read only while one is held.
private final class HandledHealth: HealthRouteSource, @unchecked Sendable {
    /// Holds the next anchored answer between the query and the keeping of its routes.
    struct Hold {
        let entered = Latch()
        let release = Latch()
        let answered = Latch()
    }

    let inner = FakeHealth()
    let handles = HealthRouteHandles()
    private let held = Mutex<Hold?>(nil)

    func holdNextAnswer() -> Hold {
        let hold = Hold()
        held.withLock { $0 = hold }
        return hold
    }

    func routes(since anchor: Data?) async throws -> HealthRouteBatch {
        let generation = handles.generation
        let batch = try await inner.routes(since: anchor)
        let hold = held.withLock { held in
            defer { held = nil }
            return held
        }
        if let hold {
            hold.entered.open()
            await hold.release.wait()
        }
        defer { hold?.answered.open() }
        guard let lease = handles.lease(batch.routeIDs.map { ($0, SyntheticRoute()) }, generation: generation) else {
            throw CancellationError()
        }
        return HealthRouteBatch(routeIDs: batch.routeIDs, newAnchor: batch.newAnchor, lease: lease)
    }

    private func need(_ id: UUID) throws {
        if handles.handle(id) == nil { throw HealthImportError.readFailed("route \(id) is not held") }
    }

    func points(ofRoute id: UUID) async throws -> [HealthRoutePoint] {
        try need(id)
        return try await inner.points(ofRoute: id)
    }

    func timeZone(ofRoute id: UUID) async throws -> TimeZone? {
        guard handles.handle(id) != nil else { return nil }
        return try await inner.timeZone(ofRoute: id)
    }

    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws {
        try await inner.startBackgroundDelivery(onChange: onChange)
    }
}

/// The phone store, cancelling the task that looks up which routes are imported.
private struct CancellingLookupState: HealthImportStateStoring {
    let inner: PhoneStore

    func healthAnchor() async throws -> Data? { try await inner.healthAnchor() }
    func setHealthAnchor(_ anchor: Data) async throws { try await inner.setHealthAnchor(anchor) }
    func isRouteImported(_ uuid: UUID) async throws -> Bool { try await inner.isRouteImported(uuid) }
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await inner.markRouteImported(uuid, source: source)
    }
    func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID> {
        withUnsafeCurrentTask { $0?.cancel() }
        return []
    }
}

/// The store's sink, keeping the order in which routes were committed.
private final class OrderSink: PointSink, RulesCheckedSink, Sendable {
    private let inner: GRDBPointSink
    private let committed = Mutex<[PointOrigin]>([])

    init(_ inner: GRDBPointSink) { self.inner = inner }

    var origins: [PointOrigin] { committed.withLock { $0 } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        committed.withLock { $0.append(origin) }
        return try await inner.commit(points, origin: origin, endOfStream: endOfStream)
    }

    func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, rules: StoreRulesRevision
    ) async throws -> PointSinkReceipt {
        committed.withLock { $0.append(origin) }
        return try await inner.commit(points, origin: origin, endOfStream: endOfStream, rules: rules)
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await inner.ackedSeq(installID: installID) }
}

/// #94: a source keeps route objects only for the runs and plans that can still read them.
@Suite struct HealthRouteLifetimeTests {
    private func save(_ health: HandledHealth, day: Int) -> UUID {
        let id = UUID()
        health.inner.save(id, healthRoute(lat: 20 + Double(day), start: healthStart.addingTimeInterval(Double(day) * 86_400)))
        return id
    }

    /// The last reference to a batch can go just after the call that used it returns, so this waits for the count.
    private func expectKept(_ count: Int, _ health: HandledHealth, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while health.handles.count != count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(health.handles.count == count, sourceLocation: sourceLocation)
    }

    @Test func aRouteIsKeptWhileAnyLeaseNamesIt() throws {
        let handles = HealthRouteHandles()
        let ids = (0..<3).map { _ in UUID() }
        var first = handles.lease([(ids[0], SyntheticRoute()), (ids[1], SyntheticRoute())], generation: 0)
        weak var replaced: AnyObject?
        replaced = handles.handle(ids[1])
        #expect(replaced != nil)
        let newer = SyntheticRoute()
        // The same route twice in one answer counts once for its lease.
        var second = handles.lease([(ids[1], SyntheticRoute()), (ids[1], newer), (ids[2], SyntheticRoute())], generation: 0)
        #expect(replaced == nil)
        #expect(handles.count == 3 && handles.handle(ids[1]) === newer)
        second?.keep(only: [ids[1]])
        #expect(handles.count == 2)
        first = nil
        #expect(handles.count == 1 && handles.handle(ids[1]) === newer)
        second = nil
        #expect(handles.count == 0)
        #expect(first == nil && second == nil)
    }

    @Test func aResetDropsEverythingAndOldLeasesAndLateAnswersChangeNothing() throws {
        let handles = HealthRouteHandles()
        let id = UUID()
        let before = handles.generation
        var old = handles.lease([(id, SyntheticRoute())], generation: before)
        handles.reset()
        #expect(handles.count == 0)
        #expect(handles.lease([(id, SyntheticRoute())], generation: before) == nil)
        let new = handles.lease([(id, SyntheticRoute())], generation: handles.generation)
        old = nil
        #expect(handles.count == 1 && old == nil)
        withExtendedLifetime(new) {}
    }

    @Test func distinctAndRepeatedBatchesLeaveNothingAfterSuccessfulRuns() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        let importer = makeImporter(health, store)
        for day in 0..<5 {
            _ = save(health, day: day)
            #expect(try await importer.run().routesImported == 1)
            try await expectKept(0, health)
        }
        for _ in 0..<3 {
            try await store.setHealthAnchor(Data("0".utf8))
            #expect(try await importer.run().routesAlreadyImported == 5)
            try await expectKept(0, health)
        }
    }

    @Test func aPlanKeepsItsRoutesUntilItIsAbandoned() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        _ = save(health, day: 0)
        _ = save(health, day: 1)
        let importer = makeImporter(health, store)
        var first: HealthImportPlan? = try await importer.preview(with: store.pointSink)
        var second: HealthImportPlan? = try await importer.preview(with: store.pointSink)
        try await expectKept(2, health)
        first = nil
        try await expectKept(2, health)
        second = nil
        try await expectKept(0, health)
        #expect(first == nil && second == nil)
    }

    /// Plan A outlives a different run B, which fails, and a confirmation while Health is locked.
    @Test func aPlanConfirmedAfterAnotherRunKeepsOrderTimeZonesAndRules() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        let a = save(health, day: 0)
        let b = save(health, day: 1)
        let east = try #require(TimeZone(secondsFromGMT: 3 * 3600))
        let west = try #require(TimeZone(secondsFromGMT: -4 * 3600))
        health.inner.setTimeZone(east, of: a)
        health.inner.setTimeZone(west, of: b)
        let sink = OrderSink(store.pointSink)
        var plan: HealthImportPlan? = try await makeImporter(health, store, sink: sink).preview(with: store.pointSink)

        _ = save(health, day: 2)
        let failing = makeImporter(health, store, sink: FlakySink(store.pointSink, failFirst: 1))
        await #expect(throws: HealthImportError.self) { try await failing.run() }
        try await expectKept(2, health)

        let importer = makeImporter(health, store, sink: sink)
        do {
            // A copy of the plan, gone at the end of this block.
            let confirmed = try #require(plan)
            health.inner.setLocked(true)
            let locked = await importer.importRoutes(of: confirmed)
            #expect(locked.error as? HealthImportError == .storeInaccessible)
            #expect(locked.report.routesImported == 0 && !locked.report.anchorAdvanced)
            health.inner.setLocked(false)
            let retry = await importer.importRoutes(of: confirmed)
            #expect(retry.error == nil && !retry.report.rulesChanged)
            #expect(retry.report.routesImported == 2 && retry.report.anchorAdvanced)
            #expect(sink.origins == [.health(routeID: a.uuidString), .health(routeID: b.uuidString)])
            let points = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
            #expect(points.map(\.utcOffsetMinutes) == Array(repeating: 180, count: 6) + Array(repeating: -240, count: 6))
        }

        plan = nil
        try await expectKept(0, health)
        #expect(plan == nil)
    }

    @Test func aPlanStillChecksItsRulesAfterAnotherRun() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        _ = save(health, day: 0)
        let importer = makeImporter(health, store)
        let plan = try await importer.preview(with: store.pointSink)
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Test", circle: zone))
        health.inner.setLocked(true)
        await #expect(throws: HealthImportError.self) { try await importer.run() }
        health.inner.setLocked(false)
        let (report, error) = await importer.importRoutes(of: plan)
        #expect(error == nil && report.rulesChanged && report.routesImported == 0)
    }

    /// #245: the cancelled run names no total, and keeps no route.
    @Test func aCancelDuringTheLookupNamesNoTotalAndKeepsNothing() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        _ = save(health, day: 0)
        let importer = HealthRouteImporter(source: health, state: CancellingLookupState(inner: store), sink: store.pointSink)
        let coordinator = HealthImportCoordinator(source: health, importer: importer, center: NotificationCenter())
        let updates = UpdateLog()
        await coordinator.setProgressHandler { updates.add($0) }
        let outcome = await coordinator.run(.manual)
        guard case let .imported(report) = outcome else { Issue.record("not imported: \(outcome)"); return }
        #expect(report.cancelled && report.routesSeen == 0 && !report.anchorAdvanced)
        #expect(HealthImportEnd(outcome) == .notStarted)
        #expect(updates.all.allSatisfy { $0.progress == nil })
        try await expectKept(0, health)
    }

    @Test func anAnswerAfterACancelKeepsNothing() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        _ = save(health, day: 0)
        let importer = makeImporter(health, store)
        let hold = health.holdNextAnswer()
        let run = Task { await importer.importRoutes() }
        await hold.entered.wait()
        run.cancel()
        #expect(await run.value.report.cancelled)
        hold.release.open()
        await hold.answered.wait()
        try await expectKept(0, health)
    }

    @Test func anAnswerAfterAResetKeepsNothing() async throws {
        let store = try PhoneStore.inMemory()
        let health = HandledHealth()
        _ = save(health, day: 0)
        let importer = makeImporter(health, store)
        let hold = health.holdNextAnswer()
        let run = Task { await importer.importRoutes() }
        await hold.entered.wait()
        health.handles.reset()
        hold.release.open()
        let (report, error) = await run.value
        #expect(error == nil && report.cancelled && report.routesImported == 0)
        try await expectKept(0, health)
    }
}
