import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// #82: a Health preview is bound to the zones and deletions it was worked out under.
@Suite struct HealthStalePlanTests {
    /// The local day of `healthRoute()` at the importer's UTC+1.
    private let routeDay = LocalDay(year: 2027, month: 1, day: 15)!

    @Test func aStalePlanStoresNothingKeepsTheAnchorAndConfirmsNothing() async throws {
        // A day deletion covers points recorded before it, so the store's clock is after the route.
        let store = try PhoneStore.inMemory(clock: { healthStart.addingTimeInterval(86_400) })
        let health = FakeHealth()
        let route = UUID()
        health.save(route, healthRoute(count: 6))
        let importer = makeImporter(health, store)
        let coordinator = HealthImportCoordinator(source: health, importer: importer)
        let plan = try await importer.preview(with: store.pointSink)
        #expect(plan.preview.receipt.stored == 6)
        _ = try await store.deleteLocally(.day(routeDay))

        let confirmed = Mutex(0)
        let outcome = await coordinator.run(confirmed: plan) { confirmed.withLock { $0 += 1 } }
        guard case let .imported(stale) = outcome else { Issue.record("not imported: \(outcome)"); return }
        #expect(stale.rulesChanged && stale.routesImported == 0 && stale.stored == 0)
        #expect(confirmed.withLock { $0 } == 0)
        #expect(try await store.healthAnchor() == nil)
        #expect(try await !store.isRouteImported(route))

        let fresh = try await importer.preview(with: store.pointSink)
        #expect(fresh.preview.receipt.stored == 0 && fresh.preview.receipt.droppedByTombstone == 6)
        let second = await coordinator.run(confirmed: fresh) { confirmed.withLock { $0 += 1 } }
        guard case let .imported(report) = second else { Issue.record("not imported: \(second)"); return }
        #expect(!report.rulesChanged && report.routesImported == 1)
        #expect(report.stored == fresh.preview.receipt.stored)
        #expect(report.droppedByTombstone == fresh.preview.receipt.droppedByTombstone)
        #expect(confirmed.withLock { $0 } == 1)
        #expect(try await store.healthAnchor() != nil)
    }

    /// The check before the run fails once and every later one would pass: the run is stale all the same.
    @Test func aFailedFirstRulesReadEndsTheConfirmedRun() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let route = UUID()
        health.save(route, healthRoute(count: 6))
        let importer = makeImporter(health, store)
        let coordinator = HealthImportCoordinator(source: health, importer: importer, center: NotificationCenter())
        // Read 1 is the preview's, read 2 the coordinator's.
        let plan = try await importer.preview(with: FailingReadPreviewer(store, failingRead: 2))

        let confirmed = Mutex(0)
        let onStart: @Sendable () -> Void = {
            confirmed.withLock { $0 += 1 }
            Task { await coordinator.registerBackgroundDelivery() }
        }
        let outcome = await coordinator.run(confirmed: plan, onStart: onStart)
        guard case let .imported(stale) = outcome else { Issue.record("not imported: \(outcome)"); return }
        #expect(stale.rulesChanged && stale.routesImported == 0 && stale.stored == 0 && !stale.anchorAdvanced)
        #expect(try await store.pendingPoints().isEmpty)
        #expect(try await !store.isRouteImported(route))
        #expect(try await store.healthAnchor() == nil)
        #expect(confirmed.withLock { $0 } == 0)
        #expect(health.registrations == 0)

        let fresh = try await importer.preview(with: store.pointSink)
        guard case let .imported(report) = await coordinator.run(confirmed: fresh, onStart: onStart) else {
            Issue.record("retry not imported")
            return
        }
        #expect(!report.rulesChanged && report.routesImported == 1 && report.stored == 6)
        #expect(confirmed.withLock { $0 } == 1)
        for _ in 0..<400 where health.registrations == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(health.registrations == 1)
    }

    /// A deletion between two routes of a confirmed run stops it before the next route, anchor unchanged.
    @Test func aRulesChangeDuringTheRunStopsBeforeTheNextRoute() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        health.save(UUID(), healthRoute(count: 6, start: healthStart.addingTimeInterval(86_400)))
        let deleteAfterFirst = DeletingSink(store, deleting: routeDay)
        let importer = HealthRouteImporter(
            source: health, state: store, sink: deleteAfterFirst, utcOffsetMinutes: { _ in 60 }, concurrency: 1)
        let plan = try await importer.preview(with: store.pointSink)
        #expect(plan.routeIDs.count == 2)
        let (report, error) = await importer.importRoutes(of: plan)
        #expect(error == nil)
        #expect(report.rulesChanged && report.routesImported == 1)
        #expect(try await store.healthAnchor() == nil)
    }

    /// The review's case: a zone removal lands after the last revision read and before the route's write. The
    /// write transaction sees it, stores and uploads none of the points the preview excluded.
    @Test func aZoneRemovedJustBeforeTheWriteStoresNothing() async throws {
        let store = try PhoneStore.inMemory()
        let zone = Zone(id: UUID(), name: "Z", circle: ZoneCircle(centre: Coordinate(latitude: 20, longitude: 40), radiusMetres: 500))
        try await store.zoneStore.save(zone)
        let health = FakeHealth()
        let route = UUID()
        health.save(route, healthRoute(count: 6))
        // Reads: the preview's, the run's before it starts, and the check just before the route's commit.
        let previewer = RemovingPreviewer(store, zone: zone.id, afterRead: 3)
        let importer = HealthRouteImporter(
            source: health, state: store, sink: store.pointSink, utcOffsetMinutes: { _ in 60 }, concurrency: 1)
        let plan = try await importer.preview(with: previewer)
        #expect(plan.preview.receipt.stored == 0 && plan.preview.receipt.droppedInZone == 6)
        let (report, error) = await importer.importRoutes(of: plan)
        #expect(error == nil)
        #expect(previewer.removed)
        #expect(report.rulesChanged && report.stored == 0 && report.routesImported == 0)
        #expect(try await store.pendingPoints().isEmpty)
        #expect(try await !store.isRouteImported(route))
        #expect(try await store.healthAnchor() == nil)
    }
}

/// The store's previewer, whose `failingRead`-th revision read fails.
private final class FailingReadPreviewer: ImportPreviewing, @unchecked Sendable {
    private let store: PhoneStore
    private let failingRead: Int
    private let reads = Mutex(0)

    init(_ store: PhoneStore, failingRead: Int) {
        self.store = store
        self.failingRead = failingRead
    }

    func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, excluding seen: Set<StoredPointKey>
    ) async throws -> CommitPreview {
        try await store.pointSink.preview(points, origin: origin, endOfStream: endOfStream, excluding: seen)
    }

    func rulesRevision() async throws -> StoreRulesRevision {
        if reads.withLock({ $0 += 1; return $0 }) == failingRead { throw HealthImportError.readFailed("revision") }
        return try await store.pointSink.rulesRevision()
    }
}

/// The store's previewer; removes `zone` right after its `afterRead`-th revision read returns.
private final class RemovingPreviewer: ImportPreviewing, @unchecked Sendable {
    private let store: PhoneStore
    private let zone: UUID
    private let afterRead: Int
    private let reads = Mutex(0)
    private let done = Mutex(false)

    init(_ store: PhoneStore, zone: UUID, afterRead: Int) {
        self.store = store
        self.zone = zone
        self.afterRead = afterRead
    }

    var removed: Bool { done.withLock { $0 } }

    func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, excluding seen: Set<StoredPointKey>
    ) async throws -> CommitPreview {
        try await store.pointSink.preview(points, origin: origin, endOfStream: endOfStream, excluding: seen)
    }

    func rulesRevision() async throws -> StoreRulesRevision {
        let revision = try await store.pointSink.rulesRevision()
        if reads.withLock({ $0 += 1; return $0 }) == afterRead {
            try await store.zoneStore.remove(id: zone)
            done.withLock { $0 = true }
        }
        return revision
    }
}

/// Commits through the store, then deletes `day` after the first commit.
private final class DeletingSink: PointSink, @unchecked Sendable {
    private let store: PhoneStore
    private let day: LocalDay
    private let done = Mutex(false)

    init(_ store: PhoneStore, deleting day: LocalDay) {
        self.store = store
        self.day = day
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await store.pointSink.commit(points, origin: origin, endOfStream: endOfStream)
        if done.withLock({ value in defer { value = true }; return !value }) {
            _ = try await store.deleteLocally(.day(day))
        }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await store.pointSink.ackedSeq(installID: installID) }
}
