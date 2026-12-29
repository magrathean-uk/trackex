import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// One route Health cannot read holds up neither the preview nor the routes after it, and is given up after a few
/// tries on different days.
@Suite struct HealthUnreadableRouteTests {
    private func seeded(_ count: Int) -> (FakeHealth, [UUID]) {
        let health = FakeHealth()
        let ids = (0..<count).map { _ in UUID() }
        for (day, id) in ids.enumerated() {
            health.save(id, healthRoute(start: healthStart.addingTimeInterval(Double(day) * 86_400)))
        }
        return (health, ids)
    }

    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "trackex.test.\(UUID().uuidString)"))
    }

    @Test func theRestIsImportedAndTheRouteIsTriedAgainUntilItIsGivenUp() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = seeded(3)
        health.setUnreadable([ids[0]])
        let clock = Mutex(healthStart)
        let state = HealthImportState(defaults: try defaults(), store: store, now: { clock.withLock { $0 } })
        let importer = HealthRouteImporter(source: health, state: state, sink: store.pointSink, utcOffsetMinutes: { _ in 60 })
        let preview = try await importer.preview(with: store.pointSink).preview
        #expect(preview.unreadable == 1 && preview.routes == 2 && preview.receipt.stored == 12)

        let first = try await importer.run()
        #expect(first.routesImported == 2 && first.stored == 12)
        #expect(first.routesUnreadable == 1 && first.routesToRetry == 1 && !first.anchorAdvanced)
        #expect(try await store.healthAnchor() == nil)
        // A run a moment later reads it again, but a second failure so soon does not count.
        let soon = try await importer.run()
        #expect(soon.routesAlreadyImported == 2 && soon.routesToRetry == 1)

        clock.withLock { $0 += 86_400 }
        #expect(try await importer.run().routesToRetry == 1)
        clock.withLock { $0 += 86_400 }
        let last = try await importer.run()
        #expect(last.routesUnreadable == 1 && last.routesToRetry == 0 && last.anchorAdvanced)
        #expect(try await store.healthAnchor() == Data("3".utf8))
    }

    /// Giving a route up stops the retries; it is no sign that Health ever handed one over.
    @Test func givingUpARouteDoesNotCountAsReadingHealth() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = seeded(1)
        health.setUnreadable([ids[0]])
        let kept = try defaults()
        let clock = Mutex(healthStart)
        let state = HealthImportState(defaults: kept, store: store, now: { clock.withLock { $0 } })
        let importer = HealthRouteImporter(source: health, state: state, sink: store.pointSink, utcOffsetMinutes: { _ in 60 })
        for _ in 1..<HealthRouteImporter.readAttempts {
            #expect(try await importer.run().routesToRetry == 1)
            clock.withLock { $0 += 86_400 }
        }
        let last = try await importer.run()
        #expect(last.routesUnreadable == 1 && last.routesToRetry == 0 && last.anchorAdvanced)
        #expect(try await store.isRouteImported(ids[0]))
        #expect(try await store.healthAnchor() == Data("1".utf8))
        #expect(!kept.bool(forKey: HealthImportState.workedKey))
        #expect((kept.dictionary(forKey: HealthImportState.unreadableKey) ?? [:]).isEmpty)

        health.save(UUID(), healthRoute(start: healthStart.addingTimeInterval(86_400)))
        #expect(try await importer.run().routesImported == 1)
        #expect(kept.bool(forKey: HealthImportState.workedKey))
    }

    @Test func aRouteThatCanBeReadAgainIsImported() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = seeded(2)
        health.setUnreadable([ids[1]])
        #expect(try await makeImporter(health, store).run().routesToRetry == 1)
        health.setUnreadable([])
        let report = try await makeImporter(health, store).run()
        #expect(report.routesImported == 1 && report.routesUnreadable == 0 && report.anchorAdvanced)
        #expect(try await store.pendingPoints().count == 12)
    }

    /// When nothing can be read, Health is the trouble: the run fails and no route is counted against.
    @Test func severalRoutesAndNoneReadableStopsTheRun() async throws {
        let store = try PhoneStore.inMemory()
        let (health, ids) = seeded(3)
        health.setUnreadable(Set(ids))
        let kept = try defaults()
        let state = HealthImportState(defaults: kept, store: store)
        let importer = HealthRouteImporter(source: health, state: state, sink: store.pointSink)
        await #expect(throws: HealthImportError.self) { try await importer.preview(with: store.pointSink) }
        await #expect(throws: HealthImportError.self) { try await importer.run() }
        #expect(kept.object(forKey: HealthImportState.unreadableKey) == nil)
        #expect(try await store.healthAnchor() == nil)
    }
}

/// The record of a Health import moves from `UserDefaults` into the store, once.
@Suite struct HealthImportStateTests {
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "trackex.test.\(UUID().uuidString)"))
    }

    @Test func anEarlierBuildsRecordMovesIntoTheStore() async throws {
        let store = try PhoneStore.inMemory()
        let kept = try defaults()
        let routes = [UUID(), UUID()]
        kept.set(Data("7".utf8), forKey: HealthImportState.anchorKey)
        kept.set(routes.map(\.uuidString) + ["not a route"], forKey: HealthImportState.routesKey)
        #expect(HealthImportState.hasLegacyRecord(kept))
        // Through the sink, which is what the app has at hand.
        let state = HealthImportState(defaults: kept, store: store.pointSink)
        #expect(try await state.isRouteImported(routes[0]))
        #expect(try await state.healthAnchor() == Data("7".utf8))
        #expect(!HealthImportState.hasLegacyRecord(kept))
        #expect(try await store.isRouteImported(routes[1]))

        let new = UUID()
        #expect(!kept.bool(forKey: HealthImportState.workedKey))
        try await state.markRouteImported(new, source: .health)
        try await state.setHealthAnchor(Data("8".utf8))
        #expect(kept.bool(forKey: HealthImportState.workedKey))
        #expect(try await store.isRouteImported(new))
        #expect(try await store.healthAnchor() == Data("8".utf8))
        #expect(kept.object(forKey: HealthImportState.routesKey) == nil)
    }

    /// The app was ended after the store took the record and before the old copy went: the newer anchor stays.
    @Test func aRepeatedMoveKeepsWhatTheStoreHas() async throws {
        let store = try PhoneStore.inMemory()
        try await store.setHealthAnchor(Data("9".utf8))
        let kept = try defaults()
        kept.set(Data("7".utf8), forKey: HealthImportState.anchorKey)
        let state = HealthImportState(defaults: kept, store: store)
        #expect(try await state.healthAnchor() == Data("9".utf8))
        #expect(!HealthImportState.hasLegacyRecord(kept))
    }

    @Test func withoutAStoreTheRecordStaysInTheDefaults() async throws {
        let kept = try defaults()
        let state = HealthImportState(defaults: kept, store: nil)
        let route = UUID()
        try await state.markRouteImported(route, source: .health)
        try await state.setHealthAnchor(Data("1".utf8))
        #expect(try await state.isRouteImported(route))
        #expect(try await state.healthAnchor() == Data("1".utf8))
        #expect(HealthImportState.hasLegacyRecord(kept))
    }
}
