import Foundation
import GRDB
import SQLite3
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// The reads of a drain: the head of the FIFO, and what a handoff reads under its transaction.
@Suite struct OutboxReadTests {
    /// The head read names what the first sendable entry of the full list names.
    @discardableResult
    private func head(_ store: PhoneStore) async throws -> OutboxOperation? {
        let head = try await store.nextSendableOperation()
        let listed = try await store.operations().first { $0.state != .quarantined }
        #expect(head == listed)
        return head
    }

    private func commit(_ store: PhoneStore, from start: TimeInterval, count: Int) async throws {
        _ = try await store.pointSink.commit(track(from: start, count: count), origin: .phone, endOfStream: true)
    }

    @Test func theHeadFollowsTheListThroughHeldSplitRequeuedAndDeletionQueues() async throws {
        let store = try PhoneStore.inMemory()
        #expect(try await head(store) == nil)

        try await commit(store, from: 0, count: 8)
        let first = try #require(try await store.formBatch(limit: 4))
        let second = try #require(try await store.formBatch(limit: 4))
        #expect(try await head(store)?.id == first.id)
        try await store.markInFlight(first.id)
        #expect(try await head(store)?.state == .inFlight)

        #expect(try await store.splitRefusedBatch(first.id))
        let half = try #require(try await head(store))
        #expect(half.id > second.id && half.pointCount == 2, "a half keeps the refused batch's place")

        try await store.quarantine(half.id, errorCode: "invalid_body")
        let other = try #require(try await head(store))
        try await store.quarantine(other.id, errorCode: "invalid_body")
        #expect(try await head(store)?.id == second.id)
        try await store.quarantine(second.id, errorCode: "invalid_body")
        #expect(try await head(store) == nil, "everything is held")

        let ticket = try await store.deleteLocally(.day(day2))
        let stale = try #require(try await head(store))
        #expect(stale.id == ticket.id.rawValue)

        // "Send again" lands between the read and the claim: the claim fails and the next read names the batch.
        #expect(try await store.requeueQuarantined() == 3)
        await #expect(throws: StoreError.operationNotAvailable(stale.id)) { try await store.markInFlight(stale.id) }
        let again = try #require(try await head(store))
        #expect(again.kind == .batch)
        try await store.markInFlight(again.id)
    }

    private func count(into steps: UnsafeMutablePointer<Int>?, _ store: PhoneStore) throws {
        try store.writer.write { db in
            guard let steps else { return sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, steps)
        }
    }

    private func headWork(held: Int) async throws -> Int {
        let store = try PhoneStore.inMemory()
        try await commit(store, from: 0, count: 1)
        try await store.writer.write { db in
            for index in 0..<held {
                try db.execute(sql: """
                    INSERT INTO outbox_operation (kind, state, created_ms) VALUES ('batch', 'quarantined', ?)
                    """, arguments: [index])
            }
        }
        let batch = try #require(try await store.formBatch())
        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        try count(into: steps, store)
        let found = try await store.nextSendableOperation()
        try count(into: nil, store)
        #expect(found?.id == batch.id)
        return steps.pointee
    }

    /// Reading the whole list, as the drain did, grows with the held operations.
    @Test func theHeadReadDoesNotGrowWithHeldOperations() async throws {
        let few = try await headWork(held: 5)
        let many = try await headWork(held: 250)
        #expect(many <= few + 100)
    }

    private func tombstoneReads<T>(_ store: PhoneStore, _ body: () throws -> T) async throws -> (T, Int) {
        let reads = Mutex(0)
        try await store.writer.write { db in
            db.trace { event in
                guard case .statement(let statement) = event, statement.sql.contains("FROM tombstone") else { return }
                reads.withLock { $0 += 1 }
            }
        }
        let value = try body()
        try await store.writer.write { db in db.trace(options: []) }
        return (value, reads.withLock { $0 })
    }

    private func body(_ points: [Point]) throws -> Data {
        try OverlandCodec.encode(points, deviceID: "synthetic-phone")
    }

    /// A handoff repairs a successor the hub holds and prepares its batch from one read of the deleted areas (it
    /// read them twice before), and gives the body that a separate read of the batch gives.
    @Test func aHandoffReadsTheDeletedAreasOnceThroughLateBreaksWithdrawalAndRetry() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 20)
        let delete = try await store.deleteLocally(.area(area))
        try await store.markInFlight(delete.id.rawValue)
        try await store.acknowledgeDelete(delete.id.rawValue, hubDeleted: 0)

        let uploaded = makePoint(20, metresNorth: 300)
        _ = try await store.pointSink.commit([uploaded], origin: .phone, endOfStream: true)
        let earlier = try #require(try await store.formBatch())
        try await store.markInFlight(earlier.id)
        try await store.acknowledgeBatch(earlier.id)

        // The last is the one withdrawn below: with nothing after it, no other fix has to take its break.
        let late = [makePoint(0), makePoint(40, metresNorth: 600), makePoint(700), makePoint(710, metresNorth: 300),
                    makePoint(720, metresNorth: 900)]
        _ = try await store.pointSink.commit(late, origin: .phone, endOfStream: true)
        let uploadedMs = uploaded.timestamp.storeMilliseconds
        // Take back the breaks and the resend that admission set, so that the handoff has to find them itself.
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE point SET break_before = 0")
            try db.execute(sql: "DELETE FROM pending_upload WHERE point_id IN (SELECT id FROM point WHERE t_ms = ?)",
                           arguments: [uploadedMs])
        }
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)

        let (first, firstReads) = try await tombstoneReads(store) {
            try store.withCurrentBatchAndWatchGaps(batch.id) { points, _ in points }
        }
        #expect(firstReads == 1)
        #expect(first.map(\.timestamp) == late.map(\.timestamp))
        #expect(first[3].breakBefore)
        let firstRead = try await store.batchPoints(batch.id)
        #expect(try body(first) == body(firstRead))
        let repaired = try await store.writer.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM point JOIN pending_upload ON pending_upload.point_id = point.id
                WHERE point.t_ms = ? AND point.break_before = 1
                """, arguments: [uploadedMs])
        }
        #expect(repaired == 1, "the uploaded successor goes again with its break")

        // A zone saved while the batch is out leaves its fix to the retry's handoff.
        try await store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: ZoneCircle(
            centre: late[4].coordinate, radiusMetres: 20)))
        try await store.releaseHandoff(batch.id, mayLand: false)
        let (second, secondReads) = try await tombstoneReads(store) {
            try store.withCurrentBatchAndInput(batch.id) { points, _, _, _, _ in points }
        }
        #expect(secondReads == 1)
        #expect(second.map(\.timestamp) == late.dropLast().map(\.timestamp))
        let secondRead = try await store.batchPoints(batch.id)
        #expect(try body(second) == body(secondRead))

        try await store.releaseHandoff(batch.id, mayLand: false)
        let third = try store.withCurrentBatch(batch.id) { $0 }
        #expect(try body(third) == body(second))
    }
}
