import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A fix one zone withdrew from upload is never queued again by a later zone save or repair (round 3 blocker 1).
@Suite struct ZoneWithdrawalTests {
    /// Unsent fixes A, B and C, 500 m apart, no breaks.
    private let fixes = [makePoint(0, metresNorth: 0), makePoint(10, metresNorth: 500), makePoint(20, metresNorth: 1000)]

    private func circle(at metres: Double) -> ZoneCircle {
        ZoneCircle(centre: Coordinate(latitude: north(metres), longitude: baseLon), radiusMetres: 150)
    }

    private func batchTimes(_ store: PhoneStore) async throws -> [Date] {
        guard let batch = try await store.formBatch() else { return [] }
        return try await store.batchPoints(batch.id).map(\.timestamp)
    }

    @Test func aSecondZoneSaveNeverQueuesAFixTheFirstWithdrew() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(fixes, origin: .phone, endOfStream: true)
        try await store.zoneStore.save(Zone(id: UUID(), name: "B", circle: circle(at: 500)))
        try await store.zoneStore.save(Zone(id: UUID(), name: "A", circle: circle(at: 0)))

        let sent = try await batchTimes(store)
        #expect(sent == [fixes[2].timestamp])
        let c = try #require(try await store.pendingPoints().first)
        #expect(c.breakBefore)
    }

    @Test func anAreaDeleteBeforeAWithdrawnFixBreaksTheNextQueuedOne() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(fixes, origin: .phone, endOfStream: true)
        try await store.zoneStore.save(Zone(id: UUID(), name: "B", circle: circle(at: 500)))
        _ = try await store.deleteLocally(.area(circle(at: 0)))

        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [fixes[2].timestamp])
        #expect(pending.first?.breakBefore == true)
    }
}

/// A break forwarded past a withdrawn fix never lands on a covered fix already sent (round 3 pre-review).
@Suite struct ZoneWithdrawalForwardTests {
    private func circle(at metres: Double) -> ZoneCircle {
        ZoneCircle(centre: Coordinate(latitude: north(metres), longitude: baseLon), radiusMetres: 150)
    }

    @Test func aForwardedBreakSkipsACoveredFixAlreadySent() async throws {
        let store = try PhoneStore.inMemory()
        // C and D are sent first; A and B, earlier, stay unsent.
        let c = makePoint(20, metresNorth: 1000), d = makePoint(30, metresNorth: 1500)
        _ = try await store.pointSink.commit([c, d], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        _ = try store.withCurrentBatch(batch.id) { $0 }
        try await store.acknowledgeBatch(batch.id)
        _ = try await store.pointSink.commit(
            [makePoint(0, metresNorth: 0), makePoint(10, metresNorth: 500)], origin: .phone, endOfStream: true)

        try await store.zoneStore.save(Zone(id: UUID(), name: "C", circle: circle(at: 1000)))
        try await store.zoneStore.save(Zone(id: UUID(), name: "B", circle: circle(at: 500)))
        _ = try await store.deleteLocally(.area(circle(at: 0)))

        #expect(try await store.pendingPoints().allSatisfy { $0.timestamp != c.timestamp })
    }
}
