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
        let resent = try store.withCurrentBatch(batch.id) { $0 }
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
                    DELETE FROM grdb_migrations WHERE identifier IN (
                        '0019-point-upload-withdrawn', '0020-outbox-handed-off', '0021-outbox-landing-window');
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
        #expect(try store.withCurrentBatch(batch.id) { $0 }.isEmpty)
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

/// Review round 2, blocker 3: a build 14 batch left in flight at the upgrade may already be on its way to the hub, so a
/// delete queued behind it is not confirmed before that upload could have landed.
@Suite struct LegacyInFlightLandingTests {
    @Test func aDeleteBehindABatchLeftInFlightByBuild14WaitsForItsLandingWindow() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let points = track(from: 0, count: 3)
        var batch: Int64 = 0
        do {
            let store = try database.open(clock: clock)
            _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
            batch = try #require(try await store.formBatch()).id
            try await store.markInFlight(batch)
            _ = try await store.deleteLocally(.day(day1))
            // Back to the build 14 schema (0018): the batch is in flight, the delete queued behind it.
            try await store.writer.write { db in
                try db.execute(sql: """
                    ALTER TABLE outbox_operation DROP COLUMN handed_off;
                    ALTER TABLE outbox_operation DROP COLUMN landing_until_ms;
                    ALTER TABLE point DROP COLUMN upload_withdrawn;
                    DELETE FROM grdb_migrations WHERE identifier IN (
                        '0019-point-upload-withdrawn', '0020-outbox-handed-off', '0021-outbox-landing-window');
                    """)
            }
        }
        let store = try database.open(clock: clock)
        // The first start: no background task holds the batch any more.
        try await store.settleHandoffs(live: [])
        try await store.acknowledgeEmptyBatch(batch)
        let delete = try #require(try await store.pendingDeletes().first).id
        try await store.markInFlight(delete)
        let again = try await store.acknowledgeDelete(delete, hubDeleted: 0)
        #expect(again == clock.now.addingTimeInterval(PhoneStore.landingWindow), "the batch may still land")
        #expect(try await store.operation(delete)?.state == .inFlight)

        clock.set(clock.now.addingTimeInterval(PhoneStore.landingWindow))
        #expect(try await store.acknowledgeDelete(delete, hubDeleted: 3) == nil)
        #expect(try await store.operation(delete)?.state == .acknowledged)
    }
}

/// A refused batch may have an earlier request that ended without a reply and can still land. When a deletion, an
/// import undo or a zone write empties that batch, a delete behind it must still wait for the request.
@Suite struct EmptiedBatchLandingTests {
    enum Emptied: CaseIterable { case dayDelete, importUndo, zone }

    @Test(arguments: Emptied.allCases)
    func aRefusedBatchThatIsEmptiedStillHoldsADeleteUntilItsRequestCannotLand(by emptied: Emptied) async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 3_600))
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit([makePoint(0, metresNorth: 500, source: .gpx)], origin: .gpx(routeID: "a#0"), endOfStream: true)
        let batch = try #require(try await store.formBatch()).id
        try await store.markInFlight(batch)
        // The first request ends with no reply; the second is refused.
        #expect(try store.withCurrentBatch(batch) { $0.count } == 1)
        try await store.releaseHandoff(batch)
        let until = clock.now.addingTimeInterval(PhoneStore.landingWindow)
        #expect(try store.withCurrentBatch(batch) { $0.count } == 1)
        try await store.quarantine(batch, errorCode: "invalid_body")

        clock.set(clock.now.addingTimeInterval(10))
        switch emptied {
        case .dayDelete: break
        case .importUndo: try await store.undoImport(try #require(try await store.importRuns().first).id)
        case .zone:
            let circle = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: circle))
        }
        try await store.deleteLocally(.day(day1))
        #expect(try await store.outboxStatus().quarantinedOperations == 0, "nothing is left to send again")
        let deletes = try await store.operations()
        #expect(deletes.count == (emptied == .importUndo ? 2 : 1))
        let delete = try #require(deletes.first).id
        #expect(try await store.landingDeadline(beforeDelete: delete) == until)
        try await store.markInFlight(delete)
        #expect(try await store.acknowledgeDelete(delete, hubDeleted: 0) == until, "the request may still land")

        clock.set(until)
        #expect(try await store.acknowledgeDelete(delete, hubDeleted: 1) == nil)
    }
}
