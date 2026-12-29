import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// #86: the landing-window index of migration 0032, taken away and put back to compare with the schema before it.
enum DeadlineIndex {
    static let name = Schema.landingIndex

    /// Drops the index and returns the migration's own statement for `create`.
    static func drop(_ store: PhoneStore) throws -> String {
        try store.writer.write { db in
            let sql = try #require(
                try String.fetchOne(db, sql: "SELECT sql FROM sqlite_schema WHERE name = ?", arguments: [name]))
            try db.execute(sql: "DROP INDEX \(name)")
            return sql
        }
    }

    static func create(_ sql: String, _ store: PhoneStore) throws {
        try store.writer.write { db in try db.execute(sql: sql) }
    }

    /// The statements naming `landing_until_ms` that `work` runs, with their values bound in, so the plans are those
    /// of the store's own SQL and not of a copy of it.
    static func statements(_ store: PhoneStore, of work: () async throws -> Void) async throws -> [String] {
        let seen = Mutex<[String]>([])
        try await store.writer.write { db in
            db.trace { event in
                if case .statement(let statement) = event { seen.withLock { $0.append(statement.expandedSQL) } }
            }
        }
        try await work()
        try await store.writer.write { db in db.trace(options: []) }
        return seen.withLock { $0.filter { $0.contains("landing_until_ms") } }
    }

    static func plan(_ sql: String, _ store: PhoneStore) throws -> String {
        try store.writer.write { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)")
                .map { $0["detail"] as String }.joined(separator: "; ")
        }
    }
}

/// #86: what the store ran before the landing index, kept as the reference for results and cost. It needs no index,
/// so it also runs on a schema that stops at 0031. The two updates are the store's own, which did not change.
enum ReleasedDeadline {
    static func landing(beforeDelete id: Int64, nowMs: Int64, _ db: Database) throws -> Int64? {
        try PhoneStore.openLegacyWindows(nowMs: nowMs, db)
        try PhoneStore.capLandingWindows(nowMs: nowMs, db)
        let latest = try Int64.fetchOne(db, sql: """
            SELECT MAX(CASE b.landing_until_ms WHEN ? THEN ? ELSE b.landing_until_ms END)
            FROM outbox_operation b, outbox_operation d
            WHERE d.id = ? AND b.kind = 'batch' AND b.landing_until_ms IS NOT NULL
              AND (COALESCE(b.order_key, b.id) < COALESCE(d.order_key, d.id)
                   OR (COALESCE(b.order_key, b.id) = COALESCE(d.order_key, d.id) AND b.id < d.id))
            """, arguments: [
                PhoneStore.cancellationPending, nowMs + Int64(PhoneStore.landingWindow * 1000), id
            ])
        return latest.flatMap { nowMs < $0 ? $0 : nil }
    }

    /// `acknowledgeDelete` as released, for a delete in flight.
    static func acknowledge(_ id: Int64, hubDeleted: Int, nowMs: Int64, _ db: Database) throws -> Int64? {
        if let landing = try landing(beforeDelete: id, nowMs: nowMs, db) {
            try db.execute(sql: """
                UPDATE outbox_operation SET hub_deleted = COALESCE(hub_deleted, 0) + ?, hub_kept = NULL
                WHERE id = ? AND kind = 'delete' AND state = 'in_flight'
                """, arguments: [hubDeleted, id])
            return landing
        }
        try db.execute(sql: """
            UPDATE outbox_operation
            SET state = 'acknowledged', hub_deleted = COALESCE(hub_deleted, 0) + ?, hub_kept = NULL, acked_ms = ?
            WHERE id = ? AND kind = 'delete' AND state = 'in_flight'
            """, arguments: [hubDeleted, nowMs, id])
        // The search for refused deletes that this one covers. No test here has one to settle.
        _ = try Row.fetchAll(db, sql: """
            SELECT t.id AS tombstone_id, q.id AS operation_id
            FROM outbox_operation d JOIN tombstone n ON n.operation_id = d.id
            JOIN tombstone t ON t.id < n.id AND t.kind = n.kind AND t.day IS n.day
                AND t.lat IS n.lat AND t.lon IS n.lon AND t.radius_m IS n.radius_m
            JOIN outbox_operation q ON q.id = t.operation_id AND q.state = 'quarantined'
            WHERE d.id = ? AND (d.resend_before_ms IS NULL OR t.deleted_ms <= d.resend_before_ms)
            """, arguments: [id])
        return nil
    }
}

/// #86: the waits a delete observes, unchanged by the landing index. Runs always; small.
@Suite struct DeadlinePlanTests {
    /// One store and its clock. Times are read and set in seconds after `noonDay1`.
    private struct Phone {
        let clock = TestClock()
        let store: PhoneStore

        init() throws {
            store = try PhoneStore.inMemory(clock: clock.function)
        }

        func at(_ seconds: TimeInterval) { clock.set(Date(timeIntervalSince1970: noonDay1 + seconds)) }

        func points(from start: TimeInterval, count: Int) async throws {
            _ = try await store.pointSink.commit(track(from: start, count: count), origin: .phone, endOfStream: true)
        }

        func batch(limit: Int = 100) async throws -> Int64 {
            try #require(try await store.formBatch(limit: limit)).id
        }

        /// A delete of a day with no points, so the batches ahead of it keep theirs.
        func delete() async throws -> Int64 {
            try await store.deleteLocally(.day(day2)).id.rawValue
        }

        /// A request that leaves and whose transport then ends with no reply.
        func unanswered(_ batch: Int64) async throws {
            _ = try store.withCurrentBatch(batch) { $0.count }
            try await store.cancelledHandoff(batch)
        }

        func deadline(_ delete: Int64) async throws -> TimeInterval? {
            try await store.landingDeadline(beforeDelete: delete).map { $0.timeIntervalSince1970 - noonDay1 }
        }

        func markAsLeftByAnEarlierBuild(_ batch: Int64) throws {
            try store.writer.write { db in
                try db.execute(
                    sql: "UPDATE outbox_operation SET landing_until_ms = -1 WHERE id = ?", arguments: [batch])
            }
        }
    }

    /// The sentinel migration 0021 leaves opens one window, which later reads do not move.
    private func legacySentinel() async throws -> [TimeInterval?] {
        let phone = try Phone()
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        try phone.markAsLeftByAnEarlierBuild(batch)
        let delete = try await phone.delete()
        var seen = [try await phone.deadline(delete)]
        phone.at(60)
        seen.append(try await phone.deadline(delete))
        phone.at(120)
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// A window stored while the clock was a week ahead is lowered once the clock is right.
    private func clockCorrection() async throws -> [TimeInterval?] {
        let phone = try Phone()
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        phone.at(7 * 86_400)
        try await phone.unanswered(batch)
        phone.at(0)
        let delete = try await phone.delete()
        var seen = [try await phone.deadline(delete)]
        phone.at(60)
        seen.append(try await phone.deadline(delete))
        phone.at(120)
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// An answered request opens no window. An unanswered one still holds the delete after a later refusal.
    private func refusals() async throws -> [TimeInterval?] {
        let phone = try Phone()
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        try await phone.store.releaseHandoff(batch, mayLand: false)
        let delete = try await phone.delete()
        var seen = [try await phone.deadline(delete)]
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        try await phone.store.releaseHandoff(batch)
        phone.at(10)
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        try await phone.store.releaseHandoff(batch, mayLand: false)
        try await phone.store.quarantine(batch, errorCode: "invalid_body")
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// Batches sent again or split get ids above the delete's but keep their place ahead of it. A batch formed after
    /// the delete never holds it.
    private func reordering() async throws -> [TimeInterval?] {
        let phone = try Phone()
        try await phone.points(from: 0, count: 4)
        _ = try await phone.batch(limit: 2)
        let refused = try await phone.batch()
        let delete = try await phone.delete()
        try await phone.points(from: 1000, count: 2)
        let later = try await phone.batch()
        try await phone.unanswered(refused)
        phone.at(30)
        try await phone.unanswered(later)
        var seen = [try await phone.deadline(delete)]

        try await phone.store.quarantine(refused, errorCode: "invalid_body")
        #expect(try await phone.store.requeueQuarantined() == 1)
        seen.append(try await phone.deadline(delete))
        let again = try #require(try await phone.store.operations().first { $0.id > later }).id
        phone.at(40)
        try await phone.unanswered(again)
        seen.append(try await phone.deadline(delete))

        #expect(try await phone.store.splitRefusedBatch(again))
        let half = try #require(try await phone.store.operations().first { $0.id > again }).id
        phone.at(50)
        try await phone.unanswered(half)
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// While a background task holds a batch there is no deadline, and the delete cannot be claimed. A window opens
    /// when the task is found gone, or when it is cancelled after a rescue confirmed the batch.
    private func outstandingTask(rescued: Bool) async throws -> [TimeInterval?] {
        let phone = try Phone()
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        let delete = try await phone.delete()
        try await phone.store.settleHandoffs(live: [batch])
        var seen = [try await phone.deadline(delete)]
        await #expect(throws: StoreError.operationNotAvailable(delete)) { try await phone.store.markInFlight(delete) }
        phone.at(20)
        if rescued {
            try await phone.store.acknowledgeBatch(batch)
            try await phone.store.cancelledHandoff(batch)
        } else {
            try await phone.store.settleHandoffs(live: [])
            try await phone.store.acknowledgeBatch(batch)
        }
        seen.append(try await phone.deadline(delete))

        try await phone.store.markInFlight(delete)
        let held = try await phone.store.acknowledgeDelete(delete, hubDeleted: 0)
        seen.append(held.map { $0.timeIntervalSince1970 - noonDay1 })
        phone.at(140)
        #expect(try await phone.store.acknowledgeDelete(delete, hubDeleted: 1) == nil)
        #expect(try await phone.store.operation(delete)?.state == .acknowledged)
        return seen
    }

    @Test func aDeleteWaitsAsItDidBeforeTheLandingIndex() async throws {
        #expect(try await legacySentinel() == [120, 120, nil], "legacy sentinel")
        #expect(try await clockCorrection() == [120, 120, nil], "clock correction")
        #expect(try await refusals() == [nil, 120], "refusals")
        #expect(try await reordering() == [120, 120, 160, 170], "reordering")
        #expect(try await outstandingTask(rescued: false) == [nil, 140, 140], "task gone")
        #expect(try await outstandingTask(rescued: true) == [nil, 140, 140], "task cancelled")
    }
}
