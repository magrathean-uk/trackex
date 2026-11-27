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
