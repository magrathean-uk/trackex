import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A batch claimed for sending but not yet handed to a transport still loses a fix a zone write covers (round 3
/// blocker 2).
@Suite struct HandoffWithdrawalTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)

    @Test func aZoneSavedAfterTheClaimButBeforeTheHandoffWithdrawsTheFix() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([makePoint(0, metresNorth: 500)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)

        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try await store.batchPoints(batch.id).isEmpty)
        #expect(try await store.pendingPoints().isEmpty)
    }
}

/// A fix spared while its batch was out and back to be sent again is withdrawn at the next handoff (round 3
/// pre-review).
@Suite struct HandoffRecheckTests {
    @Test func theNextHandoffWithdrawsAFixAZoneSparedWhileItsBatchWasOut() async throws {
        let store = try PhoneStore.inMemory()
        let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)
        _ = try await store.pointSink.commit(
            [makePoint(0, metresNorth: 500), makePoint(10, metresNorth: 1500)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        _ = try await store.claimBatchUpload(batch.id)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try await store.batchPoints(batch.id).count == 2)

        try await store.releaseHandoff(batch.id)
        let resent = try await store.claimBatchUpload(batch.id).points
        #expect(resent.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        // The fix outside stays queued with its break (the zone write moved it out of the batch then in flight).
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [makePoint(10).timestamp])
        #expect(pending.first?.breakBefore == true)
    }
}
