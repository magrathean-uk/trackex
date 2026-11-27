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
