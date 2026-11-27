import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// The restart checkpoint (`filter_state`) never keeps a fix inside a zone (#89).
@Suite struct FilterStateInteriorTests {
    private struct Stored: Decodable {
        var previousRaw: Point?
        var previousRawInside: Bool
        var held: Point?
    }

    private let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 100)

    private func stored(_ store: PhoneStore) throws -> Stored? {
        try store.filterStateBytes(.phone).map { try JSONDecoder().decode(Stored.self, from: $0) }
    }

    /// Every fix of `points` that lies inside the zone.
    private func interior(_ points: [Point]) -> Set<Coordinate> {
        Set(points.filter { ZoneSet(circles: [zone]).contains($0) }.map(\.coordinate))
    }

    @Test func enteringAZoneLeavesNoInteriorFixInTheCheckpointAndResumesWithABreak() async throws {
        let database = try TempDatabase()
        var store: PhoneStore? = try database.open()
        try await store?.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let entering = track(from: 0, count: 6, startMetres: 300, source: .phone)  // 300 to 375 m north
            + [makePoint(60, metresNorth: 460), makePoint(70, metresNorth: 480)]
        _ = try await store?.pointSink.commit(entering, origin: .phone, endOfStream: false)

        let first0 = try #require(store)
        let state = try #require(try stored(first0))
        let fixes = interior(entering)
        #expect(!fixes.isEmpty)
        #expect(state.previousRaw.map { !fixes.contains($0.coordinate) } ?? true)
        #expect(state.held.map { !fixes.contains($0.coordinate) } ?? true)
        #expect(state.previousRawInside)

        store = nil
        let reopened = try database.open()
        let before = try await reopened.pendingPoints().count
        _ = try await reopened.pointSink.commit(
            [makePoint(80, metresNorth: 650), makePoint(90, metresNorth: 700)], origin: .phone, endOfStream: true)
        let resumed = try await reopened.pendingPoints().dropFirst(before)
        let first = try #require(resumed.first)
        #expect(first.breakBefore)
        #expect(!ZoneSet(circles: [zone]).contains(first))
    }

    @Test func openingTheStoreDropsAnInteriorFixAnOlderBuildSaved() async throws {
        let database = try TempDatabase()
        let fix = makePoint(0, metresNorth: 520)
        do {
            let store = try database.open()
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
            try await store.writer.write { db in
                try FilterStateRows.save(
                    ZoneFilterState(previousRaw: fix, previousRawInside: true), stream: "phone", db)
            }
        }
        let state = try #require(try stored(database.open()))
        #expect(state.previousRaw?.coordinate == zone.centre)
        #expect(state.previousRawInside)
    }

    @Test func anUnreadableCheckpointDoesNotBlockOpeningOrSavingAZone() async throws {
        let database = try TempDatabase()
        do {
            let store = try database.open()
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
            try await store.writer.write { db in
                try db.execute(sql: "INSERT INTO filter_state (stream, state) VALUES ('phone', X'7B')")
            }
        }
        let store = try database.open()
        #expect(try store.filterStateBytes(.phone) == nil)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Work", circle: zone))
    }

    @Test func anAreaDeleteRemovesTheCheckpointsFixInsideIt() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 3), origin: .phone, endOfStream: false)
        let held = try #require(try stored(store)?.held)
        let area = ZoneCircle(centre: Coordinate(latitude: held.latitude + 0.0002, longitude: held.longitude), radiusMetres: 50)

        _ = try await store.deleteLocally(.area(area))
        let state = try #require(try stored(store))
        #expect(state.held == nil)
        #expect(state.previousRaw?.coordinate == area.centre)
    }

    @Test func aZoneSavedOverTheHeldPointRemovesItFromTheCheckpoint() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 3), origin: .phone, endOfStream: false)
        let held = try #require(try stored(store)?.held)

        let centre = Coordinate(latitude: held.latitude + 0.0002, longitude: held.longitude)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Late", circle: ZoneCircle(centre: centre, radiusMetres: 50)))
        let state = try #require(try stored(store))
        #expect(state.held == nil)
        #expect(state.previousRaw?.coordinate == centre)
        #expect(state.previousRawInside)
    }
}
