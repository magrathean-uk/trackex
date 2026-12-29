import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// The phone store, counting the lookups of imported routes; `during` runs inside each one, after its read.
private final class CountingState: HealthImportStateStoring, Sendable {
    private let inner: PhoneStore
    private let groups = Mutex<[Int]>([])
    private let during: @Sendable (_ lookup: Int) async throws -> Void

    init(_ inner: PhoneStore, during: @escaping @Sendable (_ lookup: Int) async throws -> Void = { _ in }) {
        self.inner = inner
        self.during = during
    }

    /// The size of each lookup so far.
    var lookups: [Int] { groups.withLock { $0 } }

    func healthAnchor() async throws -> Data? { try await inner.healthAnchor() }
    func setHealthAnchor(_ anchor: Data) async throws { try await inner.setHealthAnchor(anchor) }
    func isRouteImported(_ uuid: UUID) async throws -> Bool { try await inner.isRouteImported(uuid) }
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await inner.markRouteImported(uuid, source: source)
    }
    func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID> {
        let count = groups.withLock { groups in
            groups.append(uuids.count)
            return groups.count
        }
        let imported = try await inner.importedRoutes(among: uuids)
        try await during(count)
        return imported
    }
}

/// A state that can only look up one route at a time, as one written before the grouped lookup.
private struct OneByOneState: HealthImportStateStoring {
    let inner: PhoneStore

    func healthAnchor() async throws -> Data? { try await inner.healthAnchor() }
    func setHealthAnchor(_ anchor: Data) async throws { try await inner.setHealthAnchor(anchor) }
    func isRouteImported(_ uuid: UUID) async throws -> Bool { try await inner.isRouteImported(uuid) }
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await inner.markRouteImported(uuid, source: source)
    }
}

/// Which routes a run still has to read: looked up in groups, and a cancel stops between two groups.
@Suite struct HealthRouteLookupTests {
    private static let group = HealthRouteImporter.routesPerLookup

    private func importer(_ health: FakeHealth, _ store: PhoneStore, _ state: any HealthImportStateStoring) -> HealthRouteImporter {
        HealthRouteImporter(source: health, state: state, sink: store.pointSink, utcOffsetMinutes: { _ in 60 })
    }

    private struct Seeded {
        let health = FakeHealth()
        let store: PhoneStore
        let ids: [UUID]
    }

    /// `count` routes in Health without a point, those at `recorded` imported before.
    private func seeded(_ count: Int, recorded: (Int) -> Bool) async throws -> Seeded {
        let seeded = Seeded(store: try PhoneStore.inMemory(), ids: (0..<count).map { _ in UUID() })
        for id in seeded.ids { seeded.health.save(id, []) }
        try await seeded.store.adoptHealthState(
            anchor: nil, routes: seeded.ids.indices.filter(recorded).map { seeded.ids[$0] })
        return seeded
    }

    @Test func groupsAnswerAsOneLookupPerRouteDoes() async throws {
        let count = Self.group * 2 + 3
        let seeded = try await seeded(count) { $0.isMultiple(of: 2) }
        let (health, store) = (seeded.health, seeded.store)
        let ids = seeded.ids
        // Repeats, inside one group and across two, of a recorded and of a new route.
        let asked = ids + [ids[0], ids[1]] + ids.suffix(2)
        var oneByOne: [UUID] = []
        for id in asked where try await !store.isRouteImported(id) { oneByOne.append(id) }

        let state = CountingState(store)
        #expect(try await importer(health, store, state).pendingRoutes(of: asked) == oneByOne)
        #expect(state.lookups == [Self.group, Self.group, asked.count - 2 * Self.group])
        #expect(try await importer(health, store, OneByOneState(inner: store)).pendingRoutes(of: asked) == oneByOne)
        #expect(try await importer(health, store, state).pendingRoutes(of: []).isEmpty)
    }

    @Test func aRunCountsEveryRouteOnceAndReadsOnlyTheNewOnes() async throws {
        let seeded = try await seeded(Self.group + 5) { $0 >= 2 }
        let (health, store) = (seeded.health, seeded.store)
        let ids = seeded.ids
        let (report, error) = await importer(health, store, store).importRoutes()
        #expect(error == nil)
        #expect(report.routesSeen == ids.count && report.routesAlreadyImported == ids.count - 2)
        #expect(report.routesImported == 2 && report.anchorAdvanced)
        #expect(Set(health.pointReads) == Set(ids.prefix(2)))
    }

    /// The confirmation looks again: a route a background run imported after the preview is left alone.
    @Test func aRouteImportedAfterThePreviewIsCountedAndNotReadAgain() async throws {
        let seeded = try await seeded(3) { _ in false }
        let (health, store) = (seeded.health, seeded.store)
        let ids = seeded.ids
        let state = CountingState(store)
        let importer = importer(health, store, state)
        let plan = try await importer.preview(with: store.pointSink)
        #expect(plan.routeIDs == ids)
        try await store.markRouteImported(ids[1], source: .health)

        let (report, error) = await importer.importRoutes(of: plan)
        #expect(error == nil)
        #expect(report.routesSeen == 3 && report.routesAlreadyImported == 1 && report.routesImported == 2)
        #expect(health.pointReads.filter { $0 == ids[1] }.count == 1, "only the preview read it")
        #expect(report.anchorAdvanced)
    }

    /// Cancelled while the first group is looked up, with every route recorded and with a mix: no second lookup, no
    /// progress, the anchor stays, and a later run finishes the work.
    @Test(arguments: [true, false])
    func aCancelDuringTheFirstLookupStopsTheRunAsCancelled(everyRouteRecorded: Bool) async throws {
        let seeded = try await seeded(Self.group * 2) { everyRouteRecorded || $0.isMultiple(of: 2) }
        let (health, store) = (seeded.health, seeded.store)
        let ids = seeded.ids
        let state = CountingState(store) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let steps = Mutex(0)
        let cancelling = importer(health, store, state)
        let (report, error) = await Task {
            await cancelling.importRoutes { _ in steps.withLock { $0 += 1 } }
        }.value
        #expect(error == nil, "a cancel is no failure")
        #expect(report.cancelled && !report.anchorAdvanced && report.routesImported == 0)
        #expect(state.lookups == [Self.group])
        #expect(steps.withLock { $0 } == 0)
        #expect(health.pointReads.isEmpty)
        #expect(try await store.healthAnchor() == nil)

        let (retry, retryError) = await importer(health, store, store).importRoutes()
        #expect(retryError == nil)
        #expect(!retry.cancelled && retry.anchorAdvanced && retry.routesSeen == ids.count)
        #expect(retry.routesImported == (everyRouteRecorded ? 0 : Self.group))
    }

    /// The first group is in the count by then, but not what the rest holds: no total is better than a wrong one.
    @Test func aCancelInALaterLookupReportsNoPartialTotal() async throws {
        let seeded = try await seeded(Self.group * 3) { $0 < Self.group }
        let plan = HealthImportPlan(
            preview: ImportPreview(), routeIDs: seeded.ids, anchor: nil, newAnchor: Data("1".utf8))
        for confirmed in [false, true] {
            let state = CountingState(seeded.store) { if $0 == 2 { withUnsafeCurrentTask { $0?.cancel() } } }
            let cancelling = importer(seeded.health, seeded.store, state)
            let (report, error) = await Task {
                confirmed ? await cancelling.importRoutes(of: plan) : await cancelling.importRoutes()
            }.value
            #expect(error == nil && report.cancelled)
            #expect(report.routesSeen == 0 && report.routesAlreadyImported == 0 && report.routesImported == 0)
            #expect(state.lookups.count == 2)
        }
    }

    @Test func aCancelDuringTheLookupEndsAPreviewAndAConfirmedImport() async throws {
        let seeded = try await seeded(Self.group + 1) { _ in false }
        let (health, store) = (seeded.health, seeded.store)
        let plan = try await importer(health, store, store).preview(with: store.pointSink)
        let reads = health.pointReads.count
        let state = CountingState(store) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let cancelling = importer(health, store, state)

        let preview = Task { try await cancelling.preview(with: store.pointSink) }
        await #expect(throws: CancellationError.self) { try await preview.value }
        #expect(state.lookups == [Self.group])

        let (report, error) = await Task { await cancelling.importRoutes(of: plan) }.value
        #expect(error == nil)
        #expect(report.cancelled && report.routesImported == 0 && !report.anchorAdvanced)
        #expect(state.lookups == [Self.group, Self.group])
        #expect(health.pointReads.count == reads)
        #expect(try await store.healthAnchor() == nil)
    }

    /// The real store answers a cancelled read with an error of its own accord; that too is a cancel, not a failure.
    @Test func aRunOfACancelledTaskWithAStateThatAsksForEachIsCancelled() async throws {
        let seeded = try await seeded(3) { _ in true }
        let (health, store) = (seeded.health, seeded.store)
        let entered = Latch()
        let release = Latch()
        let stalled = HoldingState(inner: OneByOneState(inner: store), entered: entered, release: release)
        let holding = importer(health, store, stalled)
        let run = Task { await holding.importRoutes() }
        await entered.wait()
        run.cancel()
        release.open()
        let (report, error) = await run.value
        #expect(error == nil && report.cancelled && !report.anchorAdvanced)
    }

    @Test func aFailedLookupStopsTheRunWithTheAnchorUnchanged() async throws {
        let seeded = try await seeded(Self.group + 1) { _ in false }
        let (health, store) = (seeded.health, seeded.store)
        let state = CountingState(store) { if $0 == 2 { throw HealthImportError.readFailed("lookup") } }
        let (report, error) = await importer(health, store, state).importRoutes()
        #expect(error as? HealthImportError == .readFailed("lookup"))
        #expect(!report.cancelled && report.routesImported == 0 && report.routesSeen == Self.group)
        #expect(try await store.healthAnchor() == nil)
    }

    /// An earlier build's list moves into the store at the first lookup; without a store the list itself answers.
    @Test func theAppsStateAnswersFromTheStoreAndFromAnEarlierBuildsList() async throws {
        let kept = try #require(UserDefaults(suiteName: "trackex.test.\(UUID().uuidString)"))
        let ids = (0..<3).map { _ in UUID() }
        kept.set([ids[0].uuidString, "not a route"], forKey: HealthImportState.routesKey)
        #expect(try await HealthImportState(defaults: kept, store: nil).importedRoutes(among: ids) == [ids[0]])

        let store = try PhoneStore.inMemory()
        try await store.markRouteImported(ids[2], source: .health)
        let state = HealthImportState(defaults: kept, store: store.pointSink)
        #expect(try await state.importedRoutes(among: ids) == [ids[0], ids[2]])
        #expect(!HealthImportState.hasLegacyRecord(kept))
        #expect(try await state.importedRoutes(among: []).isEmpty)
    }
}

/// A state whose first lookup waits for `release`.
private struct HoldingState: HealthImportStateStoring {
    let inner: OneByOneState
    let entered: Latch
    let release: Latch

    func healthAnchor() async throws -> Data? { try await inner.healthAnchor() }
    func setHealthAnchor(_ anchor: Data) async throws { try await inner.setHealthAnchor(anchor) }
    func isRouteImported(_ uuid: UUID) async throws -> Bool {
        entered.open()
        await release.wait()
        return try await inner.isRouteImported(uuid)
    }
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await inner.markRouteImported(uuid, source: source)
    }
}
