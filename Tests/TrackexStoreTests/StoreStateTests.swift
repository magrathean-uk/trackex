import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct ZoneStoreTests {
    @Test func saveReplacesByIDAndRemoveDeletes() async throws {
        let zones = try PhoneStore.inMemory().zoneStore
        let id = UUID()
        let centre = Coordinate(latitude: baseLat, longitude: baseLon)
        try await zones.save(Zone(id: id, name: "A", circle: ZoneCircle(centre: centre, radiusMetres: 150)))
        try await zones.save(Zone(id: id, name: "B", circle: ZoneCircle(centre: centre, radiusMetres: 300)))
        #expect(try await zones.zones() == [Zone(id: id, name: "B", circle: ZoneCircle(centre: centre, radiusMetres: 300))])
        try await zones.remove(id: id)
        #expect(try await zones.zones().isEmpty)
    }

    @Test func radiusOutOfRangeIsRefused() async throws {
        let zones = try PhoneStore.inMemory().zoneStore
        for radius in [9.0, 5001.0, .infinity] {
            await #expect(throws: StoreError.radiusOutOfRange(radius)) {
                try await zones.save(Zone(
                    id: UUID(), name: "X",
                    circle: ZoneCircle(centre: Coordinate(latitude: baseLat, longitude: baseLon), radiusMetres: radius)))
            }
        }
        #expect(try await zones.zones().isEmpty)
    }

    @Test func updatesEmitTheCurrentZonesThenChanges() async throws {
        let zones = try PhoneStore.inMemory().zoneStore
        var iterator = zones.updates().makeAsyncIterator()
        #expect(await iterator.next() == [])
        let zone = Zone(id: UUID(), name: "A", circle: ZoneCircle(centre: Coordinate(latitude: 1, longitude: 2), radiusMetres: 100))
        try await zones.save(zone)
        #expect(await iterator.next() == [zone])
    }
}

@Suite struct OutboxRowsTests {
    @Test func batchesFormInOrderAndLeavePendingOnlyWhenAcknowledged() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 5)
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let first = try #require(try await store.formBatch(limit: 3))
        let second = try #require(try await store.formBatch(limit: 3))
        #expect(try await store.formBatch() == nil)
        #expect(first.id < second.id)
        #expect(try await store.batchPoints(first.id) == Array(points[0..<3]))
        #expect(try await store.batchPoints(second.id) == Array(points[3..<5]))

        await #expect(throws: StoreError.operationNotAvailable(first.id)) { try await store.acknowledgeBatch(first.id) }
        try await store.markInFlight(first.id)
        await #expect(throws: StoreError.operationNotAvailable(first.id)) { try await store.markInFlight(first.id) }
        try await store.acknowledgeBatch(first.id)
        #expect(try await store.pendingPoints() == Array(points[3..<5]))
        #expect(try await store.operations().map(\.id) == [second.id])
        #expect(try store.rowCount("point") == 5)
    }

    @Test func batchLimitMustLieWithinTheIngestMaximum() async throws {
        let store = try PhoneStore.inMemory()
        for limit in [0, Contract.maxOverlandFeatures + 1] {
            await #expect(throws: StoreError.invalidBatchLimit(limit)) { try await store.formBatch(limit: limit) }
        }
    }
}

@Suite struct ImportStateTests {
    @Test func healthAnchorAndImportedRoutesPersist() async throws {
        let db = try TempDatabase()
        let route = UUID()
        do {
            let store = try db.open()
            #expect(try await store.healthAnchor() == nil)
            try await store.setHealthAnchor(Data([1, 2]))
            try await store.setHealthAnchor(Data([3]))
            #expect(try await !store.isRouteImported(route))
            try await store.markRouteImported(route, source: .health)
            try await store.markRouteImported(route, source: .health)
        }
        let store = try db.open()
        #expect(try await store.healthAnchor() == Data([3]))
        #expect(try await store.isRouteImported(route))
        #expect(try store.rowCount("imported_route") == 1)
    }
}
