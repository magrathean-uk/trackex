import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct StoreClosingTests {
    @Test func aRetiredReaderCannotReadTheHistory() async throws {
        let store = try PhoneStore.inMemory()
        let zones = store.zoneStore
        try store.close()
        try store.close()
        await #expect(throws: (any Error).self) { try await zones.zones() }
    }
}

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

    @Test func aZoneCentredBeyond84DegreesIsRefused() async throws {
        let zones = try PhoneStore.inMemory().zoneStore
        // The review's zone: 5 km around (84.95, 0), whose route at 84.995 N lies outside the renderer's clip.
        for (latitude, radius) in [(84.95, 5000.0), (85.0, 5000.0), (-84.01, 10.0), (89.0, 10.0), (-90.0, 10.0)] {
            let circle = ZoneCircle(centre: Coordinate(latitude: latitude, longitude: 0), radiusMetres: radius)
            #expect(!circle.staysWithinMapLatitudes)
            await #expect(throws: StoreError.zoneBeyondMapLatitudes) {
                try await zones.save(Zone(id: UUID(), name: "Pole", circle: circle))
            }
        }
        #expect(try await zones.zones().isEmpty)
        for latitude in [84.0, -84.0] {
            let edge = ZoneCircle(centre: Coordinate(latitude: latitude, longitude: 10), radiusMetres: 5000)
            try await zones.save(Zone(id: UUID(), name: "Edge", circle: edge))
        }
        #expect(try await zones.zones().count == 2)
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
    @Test func liveRowsFormBatchesBeforeImportedOnes() async throws {
        let store = try PhoneStore.inMemory()
        let imported = track(from: 0, count: 4, source: .gpx)
        let live = track(from: 1000, count: 3, source: .phone)
        _ = try await store.pointSink.commit(imported, origin: .gpx(routeID: "file"), endOfStream: true)
        _ = try await store.pointSink.commit(live, origin: .phone, endOfStream: true)

        let first = try #require(try await store.formBatch(limit: 5))
        let second = try #require(try await store.formBatch(limit: 5))
        #expect(try await store.formBatch() == nil)
        // Live rows lead the first batch, then imported rows fill it; each in commit order.
        #expect(first.pointCount == 5)
        #expect(try await store.batchPoints(first.id) == Array(imported[0..<2]) + live)
        #expect(try await store.batchPoints(second.id) == Array(imported[2..<4]))
    }

    @Test func theLiveScanIsBoundedAndNeverStarvesOlderLiveRows() async throws {
        let store = try PhoneStore.inMemory()
        let live = track(from: 0, count: 2, source: .phone)
        let imported = track(from: 1000, count: 6, source: .gpx)
        _ = try await store.pointSink.commit(live, origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(imported, origin: .gpx(routeID: "file"), endOfStream: true)

        // The newest three unbatched rows are all imported, so the live rows lie outside the window.
        let first = try #require(try await store.formBatch(limit: 4, liveScanWindow: 3))
        #expect(try await store.batchPoints(first.id) == live + Array(imported[0..<2]))
        let second = try #require(try await store.formBatch(limit: 4, liveScanWindow: 3))
        #expect(try await store.batchPoints(second.id) == Array(imported[2..<6]))
        #expect(try await store.formBatch(limit: 4, liveScanWindow: 3) == nil)
    }

    /// An unbounded scan would find the live row behind the older imported ones and put it in a batch of two;
    /// the bounded one never sees it (it lies outside the newest three rows), so the batch is the two oldest rows.
    @Test func aLiveRowOutsideTheWindowDoesNotJumpTheQueue() async throws {
        let store = try PhoneStore.inMemory()
        let older = track(from: 0, count: 3, source: .gpx)
        let live = track(from: 1000, count: 1, source: .phone)
        let newer = track(from: 2000, count: 6, source: .gpx)
        _ = try await store.pointSink.commit(older, origin: .gpx(routeID: "a"), endOfStream: true)
        _ = try await store.pointSink.commit(live, origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(newer, origin: .gpx(routeID: "b"), endOfStream: true)

        let first = try #require(try await store.formBatch(limit: 2, liveScanWindow: 3))
        #expect(try await store.batchPoints(first.id) == Array(older[0..<2]))
        let second = try #require(try await store.formBatch(limit: 2, liveScanWindow: 3))
        #expect(try await store.batchPoints(second.id) == [older[2]] + live)
    }

    @Test func aLiveRowInsideTheWindowLeadsTheBatch() async throws {
        let store = try PhoneStore.inMemory()
        let imported = track(from: 0, count: 4, source: .gpx)
        let live = track(from: 1000, count: 2, source: .phone)
        _ = try await store.pointSink.commit(imported, origin: .gpx(routeID: "file"), endOfStream: true)
        _ = try await store.pointSink.commit(live, origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch(limit: 3, liveScanWindow: 3))
        #expect(try await store.batchPoints(batch.id) == [imported[0]] + live)
    }

    /// #207: rows with no recorded hub position past the window wait for the managed rows before them, and still go out.
    @Test func unpositionedRowsPastTheWindowGoOutInTheirPlace() async throws {
        let store = try PhoneStore.inMemory()
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        let older = track(from: 0, count: 2, source: .gpx)
        let managed = track(from: 1000, count: 6, source: .gpx)
        let newer = track(from: 2000, count: 2, source: .gpx)
        _ = try await store.pointSink.commit(older, origin: .gpx(routeID: "a"), endOfStream: true)
        _ = try await store.pointSink(managedInputPosition: { position })
            .commit(managed, origin: .gpx(routeID: "b"), endOfStream: true)
        _ = try await store.pointSink.commit(newer, origin: .gpx(routeID: "c"), endOfStream: true)

        for (points, expected) in [(older, nil), (Array(managed[0..<4]), position), (Array(managed[4...]), position), (newer, nil)] {
            let batch = try #require(try await store.formBatch(limit: 4, liveScanWindow: 4))
            #expect(try await store.batchPoints(batch.id) == points)
            #expect(try await store.managedInputPosition(for: batch.id) == expected)
        }
        #expect(try await store.formBatch(limit: 4, liveScanWindow: 4) == nil)
    }

    @Test func pendingPointsOfOneDayExcludeTheOthers() async throws {
        let store = try PhoneStore.inMemory()
        let first = track(from: 0, count: 3)
        let next = (0..<2).map { makePoint(86_400 + Double($0) * 10, metresNorth: Double($0)) }
        _ = try await store.pointSink.commit(first + next, origin: .phone, endOfStream: true)
        #expect(try await store.pendingPoints(on: day1) == first)
        #expect(try await store.pendingPoints(on: day2) == next)
        #expect(try await store.pendingPoints(on: LocalDay("2026-03-09")!).isEmpty)
    }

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
            #expect(try await store.importedRoutes(among: [route]).isEmpty)
            try await store.markRouteImported(route, source: .health)
            try await store.markRouteImported(route, source: .health)
        }
        let store = try db.open()
        #expect(try await store.healthAnchor() == Data([3]))
        #expect(try await store.isRouteImported(route))
        #expect(try await store.importedRoutes(among: [UUID(), route, UUID(), route]) == [route])
        #expect(try await store.pointSink.importedRoutes(among: [route]) == [route])
        #expect(try await store.importedRoutes(among: []).isEmpty)
        #expect(try store.rowCount("imported_route") == 1)
    }
}
