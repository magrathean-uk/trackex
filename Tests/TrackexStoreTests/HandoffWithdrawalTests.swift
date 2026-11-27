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
        _ = try store.withCurrentBatch(batch.id) { $0 }
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try await store.batchPoints(batch.id).count == 2)

        try await store.releaseHandoff(batch.id)
        let resent = try store.withCurrentBatch(batch.id) { $0.points }
        #expect(resent.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        // The fix outside stays queued with its break (the zone write moved it out of the batch then in flight).
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [makePoint(10).timestamp])
        #expect(pending.first?.breakBefore == true)
    }
}

/// `handed_off` means a transport holds the batch: a build 14 store's batch left in flight is not handed off after the
/// upgrade, and the next handoff rechecks a batch whatever an earlier transport left (round 4 blockers 1 and 2).
@Suite struct HandoffUpgradeTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)

    @Test func aBatchLeftInFlightAtMigration0018IsNotHandedOffAfterTheUpgrade() async throws {
        let database = try TempDatabase()
        do {
            let store = try database.open()
            _ = try await store.pointSink.commit([makePoint(0, metresNorth: 500)], origin: .phone, endOfStream: true)
            let batch = try #require(try await store.formBatch())
            try await store.markInFlight(batch.id)
            // Back to the build 14 schema: migrations 0019 and 0020 not yet applied.
            try await store.writer.write { db in
                try db.execute(sql: """
                    ALTER TABLE outbox_operation DROP COLUMN handed_off;
                    ALTER TABLE outbox_operation DROP COLUMN landing_until_ms;
                    ALTER TABLE point DROP COLUMN upload_withdrawn;
                    DROP TABLE outbox_hub;
                    DELETE FROM grdb_migrations WHERE identifier IN (
                        '0019-point-upload-withdrawn', '0020-outbox-handed-off', '0021-outbox-landing-window',
                        '0022-outbox-hub');
                    """)
            }
        }
        let store = try database.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func aHandoffAfterAnEarlierTransportRechecksTheBatch() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([makePoint(0, metresNorth: 500)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        _ = try store.withCurrentBatch(batch.id) { $0 }
        // The transport ended without telling the store (a process that died): the mark is still set.
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try store.withCurrentBatch(batch.id) { $0.points }.isEmpty)
    }

    @Test func aNewProcessHandsOffOnlyTheBatchesALiveTaskHolds() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([makePoint(0, metresNorth: 500)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        _ = try store.withCurrentBatch(batch.id) { $0 }

        try await store.settleHandoffs(live: [])
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        #expect(try await store.pendingPoints().isEmpty)
    }
}
