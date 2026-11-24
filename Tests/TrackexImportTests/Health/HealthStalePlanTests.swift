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
