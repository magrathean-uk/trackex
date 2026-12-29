import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct ManagedInputHoldTests {
    private func batchIDs(_ store: PhoneStore) async throws -> [Int64?] {
        try await store.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT u.batch_id AS batch FROM pending_upload u JOIN point p ON p.id = u.point_id ORDER BY p.t_ms
                """).map { $0["batch"] as Int64? }
        }
    }

    /// F5: a point an area delete holds back stays in its batch when the managed cutoff unbatches the older rows;
    /// outside a batch it would never be formed into one, sent or settled.
    @Test func aDeleteHeldPointStaysInItsBatchWhenTheCutoffMovesOlderRowsOut() async throws {
        let store = try PhoneStore.inMemory()
        let held = makePoint(0, metresNorth: 0)
        let older = makePoint(5, metresNorth: 1000)
        let current = makePoint(100, metresNorth: 2000)
        _ = try await store.pointSink.commit([held, older, current], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        // An area delete is queued for the hub with the first point held behind it (as `markBreak` and the purge
        // plan leave it); the delete itself removes nothing here.
        let far = ZoneCircle(centre: Coordinate(latitude: north(50_000), longitude: baseLon), radiusMetres: 20)
        let ticket = try await store.deleteLocally(.area(far))
        try await store.writer.write { db in
            try db.execute(sql: """
                INSERT INTO area_delete_hold (point_id, operation_id, removed_gap)
                SELECT p.id, ?, 0 FROM point p WHERE p.t_ms = ?
                """, arguments: [ticket.id.rawValue, held.timestamp.storeMilliseconds])
        }
        #expect(try await batchIDs(store) == [batch.id, batch.id, batch.id])

        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        let cutoff = Date(timeIntervalSince1970: noonDay1 + 50)
        try await store.bindUnpositionedInput(
            batch.id, acceptance: HubInputAcceptance(position: position, recordedAtOrAfter: cutoff))

        // The older, unheld row leaves the batch; the bound current one stays. The held row moves to an operation
        // of its own (APP-09) so the managed batch is not mixed, and it is still in a batch.
        let after = try await batchIDs(store)
        let own = try #require(after[0])
        #expect(own != batch.id)
        #expect(after == [own, nil, batch.id])
        #expect(try await store.managedInputPosition(for: batch.id) == position)
    }

    /// A cutoff a hair after a whole millisecond does not take the fix at that millisecond. `ceil` of the cutoff in
    /// seconds times 1,000 can round back down to it, which bound a fix recorded before the cutoff.
    @Test func theCutoffLeavesOutTheFixJustBeforeIt() async throws {
        func justAfter(_ millisecond: Int64) -> Date {
            Date(timeIntervalSince1970: (Double(millisecond) / 1000).nextUp)
        }
        let start = Date(timeIntervalSince1970: noonDay1).storeMilliseconds
        let boundary = try #require((start + 1000..<start + 2000).first {
            ceil(justAfter($0).timeIntervalSince1970 * 1000) == Double($0)
        })
        let offset = Double(boundary) / 1000 - noonDay1
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(
            [makePoint(offset, metresNorth: 0), makePoint(offset + 0.001, metresNorth: 1000)],
            origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())

        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        try await store.bindUnpositionedInput(
            batch.id, acceptance: HubInputAcceptance(position: position, recordedAtOrAfter: justAfter(boundary)))

        #expect(try await batchIDs(store) == [nil, batch.id])
        #expect(try await store.managedInputPosition(for: batch.id) == position)
    }
}
