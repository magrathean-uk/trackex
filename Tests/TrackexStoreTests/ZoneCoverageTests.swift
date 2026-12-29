import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Every (lat, lon) pair in a JSON value, however nested.
private func coordinates(in data: Data) throws -> [Coordinate] {
    func walk(_ value: Any) -> [Coordinate] {
        if let object = value as? [String: Any] {
            var found: [Coordinate] = []
            if let lat = object["lat"] as? Double, let lon = object["lon"] as? Double {
                found.append(Coordinate(latitude: lat, longitude: lon))
            }
            return found + object.values.flatMap(walk)
        }
        if let array = value as? [Any] { return array.flatMap(walk) }
        return []
    }
    return walk(try JSONSerialization.jsonObject(with: data))
}

/// Saving or editing a zone, and watch batches held for a gap, never leave a covered fix to be uploaded (round 2
/// blockers 1 and 4), and a break a deleted area owed survives a restart (round 2 medium).
@Suite struct ZoneCoverageTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)
    private var set: ZoneSet { ZoneSet(circles: [zone]) }

    @Test func savingAZoneOverAnUnsentFixRemovesItsUploadAndBreaksTheRouteThere() async throws {
        let store = try PhoneStore.inMemory()
        let route = track(from: 0, count: 40, startMetres: 200)  // 200 to 785 m north, through the zone
        _ = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)
        let pointsBefore = try store.rowCount("point")

        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let pending = try await store.pendingPoints()
        #expect(pending.allSatisfy { !set.contains($0) })
        #expect(try store.rowCount("point") == pointsBefore)
        let after = try #require(pending.first { $0.timestamp > (route.last { set.contains($0) }?.timestamp ?? .distantPast) })
        #expect(after.breakBefore)
    }

    @Test func aCoveredFixAlreadyInFlightIsNeverQueuedAgain() async throws {
        let store = try PhoneStore.inMemory()
        // A withdrawn fix (unbatched), then fixes already handed to the hub, then one outside.
        _ = try await store.pointSink.commit(track(from: 0, count: 2, startMetres: 470), origin: .phone, endOfStream: false)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        _ = try store.withCurrentBatch(batch.id) { $0 }
        _ = try await store.pointSink.commit(
            [makePoint(20, metresNorth: 495), makePoint(30, metresNorth: 900)], origin: .phone, endOfStream: true)
        let inFlightBefore = try await store.batchPoints(batch.id).count

        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try await store.batchPoints(batch.id).count == inFlightBefore)
        let unbatched = try await store.pendingPoints().filter { set.contains($0) }
        #expect(unbatched.count == inFlightBefore)
        #expect(try await store.pendingPoints().first { $0.timestamp == makePoint(30).timestamp }?.breakBefore == true)
    }

    @Test func movingAZoneOverAnUnsentFixRemovesItsUpload() async throws {
        let store = try PhoneStore.inMemory()
        let id = UUID()
        let away = ZoneCircle(centre: Coordinate(latitude: north(5000), longitude: baseLon), radiusMetres: 150)
        try await store.zoneStore.save(Zone(id: id, name: "Home", circle: away))
        _ = try await store.pointSink.commit(track(from: 0, count: 40, startMetres: 200), origin: .phone, endOfStream: true)

        try await store.zoneStore.save(Zone(id: id, name: "Home", circle: zone))
        #expect(try await store.pendingPoints().allSatisfy { !set.contains($0) })
    }

    @Test func aWatchBatchHeldForAGapKeepsNoInteriorFix() async throws {
        let database = try TempDatabase()
        let store = try database.open()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let second = [makePoint(100, metresNorth: 300, source: .watch), makePoint(110, metresNorth: 470, source: .watch),
                      makePoint(120, metresNorth: 700, source: .watch)]
        _ = try await store.pointSink.commit(second, origin: watchOrigin(2), endOfStream: true)

        let rows = try await store.writer.read { db in try Data.fetchAll(db, sql: "SELECT points FROM watch_held") }
        #expect(rows.count == 1)
        for row in rows { #expect(try coordinates(in: row).allSatisfy { !set.contains($0) }) }

        // Removing the zone before the gap closes must not let the fix through.
        let zones = try await store.zoneStore.zones()
        for z in zones { try await store.zoneStore.remove(id: z.id) }
        _ = try await store.pointSink.commit([makePoint(0, metresNorth: 0, source: .watch)], origin: watchOrigin(1), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.count >= 3)
        #expect(!pending.contains { set.contains($0) })
        #expect(pending.first { $0.timestamp == second[2].timestamp }?.breakBefore == true)
    }

    /// #168: the repair at open keeps the outside fix and the break owed after it, and the repaired batch is then
    /// acknowledged and repeated like any other.
    @Test func openingTheStoreScrubsAHeldBatchAnOlderBuildWrote() async throws {
        let database = try TempDatabase()
        let outside = makePoint(100, metresNorth: 300, source: .watch)
        let covered = makePoint(110, metresNorth: 480, source: .watch)
        let raw = [outside, covered]
        #expect(!set.contains(outside) && set.contains(covered))
        do {
            let store = try database.open()
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
            try await store.writer.write { db in
                try db.execute(
                    sql: "INSERT INTO watch_held (install_id, seq, points, received_ms) VALUES (?, 2, ?, ?)",
                    arguments: [watchInstall.uuidString, try JSONEncoder().encode(raw), Int64(noonDay1 * 1000)])
            }
        }
        let store = try database.open()
        func heldPayloads() async throws -> [Data] {
            try await store.writer.read { db in try Data.fetchAll(db, sql: "SELECT points FROM watch_held") }
        }
        let rows = try await heldPayloads()
        try #require(rows.count == 1)
        let repaired = try HeldBatch.decoded(rows[0])
        #expect(repaired.points == [outside], "the outside fix is kept exactly, with no break before it")
        #expect(repaired.breakAfter, "the covered fix after it leaves a break owed")
        let found = try coordinates(in: rows[0])
        #expect(found.count == 1 && found.allSatisfy { !set.contains($0) }, "no covered coordinates")

        // Sent again while still held: not acknowledged, and the repaired payload is unchanged.
        let early = try await store.pointSink.commit(raw, origin: watchOrigin(2), endOfStream: true)
        #expect(early.repeatedBatch && early.ackedSeq == 0 && early.stored == 0)
        #expect(try await heldPayloads() == rows)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 0)

        let first = makePoint(0, source: .watch)
        let closing = try await store.pointSink.commit([first], origin: watchOrigin(1), endOfStream: true)
        #expect(closing.ackedSeq == 2 && closing.stored == 2)
        #expect(try await heldPayloads().isEmpty)

        for (seq, batch) in [(1, [first]), (2, raw)] {
            let retry = try await store.pointSink.commit(batch, origin: watchOrigin(seq), endOfStream: true)
            #expect(retry.repeatedBatch && retry.ackedSeq == 2 && retry.stored == 0)
        }
        #expect(try store.rowCount("point") == 2)

        // Its edge from the outside fix stays clear of the zone, so only the owed break can mark it.
        let next = makePoint(200, metresNorth: 250, source: .watch)
        _ = try await store.pointSink.commit([next], origin: watchOrigin(3), endOfStream: true)
        let pending = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        #expect(pending.map(\.timestamp) == [first, outside, next].map(\.timestamp))
        #expect(pending.map(\.breakBefore) == [false, false, true])
        #expect(pending.allSatisfy { !set.contains($0) })
    }

    @Test func aBreakOwedByADeletedAreaSurvivesARestart() async throws {
        let database = try TempDatabase()
        do {
            let store = try database.open()
            _ = try await store.pointSink.commit(
                [makePoint(0, metresNorth: 300), makePoint(10, metresNorth: 500)], origin: .phone, endOfStream: false)
            _ = try await store.deleteLocally(.area(zone))
        }
        let store = try database.open()
        _ = try await store.pointSink.commit(
            [makePoint(20, metresNorth: 700), makePoint(30, metresNorth: 720)], origin: .phone, endOfStream: true)
        let pending = try await store.pendingPoints()
        let resumed = try #require(pending.first { $0.timestamp >= makePoint(20).timestamp })
        #expect(resumed.breakBefore)
    }
}
