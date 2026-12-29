import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A transport task cannot be rolled back, so none may be created before the handoff mark is committed.
@Suite struct HandoffCommitTests {
    enum Failure: CaseIterable {
        case update, commit

        /// Makes setting the mark fail at once, or only when the transaction commits (a deferred foreign key).
        var sql: String {
            switch self {
            case .update:
                """
                CREATE TRIGGER fail_mark BEFORE UPDATE OF handed_off ON outbox_operation WHEN NEW.handed_off = 1
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """
            case .commit:
                """
                CREATE TABLE fail_parent (id INTEGER PRIMARY KEY);
                CREATE TABLE fail_child (parent INTEGER REFERENCES fail_parent(id) DEFERRABLE INITIALLY DEFERRED);
                CREATE TRIGGER fail_mark AFTER UPDATE OF handed_off ON outbox_operation WHEN NEW.handed_off = 1
                BEGIN INSERT INTO fail_child VALUES (1); END
                """
            }
        }
    }

    private struct Refused: Error {}

    private func batch(in store: PhoneStore) async throws -> Int64 {
        _ = try await store.pointSink.commit([makePoint(0)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        return batch.id
    }

    private func mark(_ id: Int64, _ queue: DatabaseQueue) throws -> Int? {
        try queue.read { db in try Int.fetchOne(db, sql: "SELECT handed_off FROM outbox_operation WHERE id = ?", arguments: [id]) }
    }

    @Test(arguments: Failure.allCases)
    func noTransportIsCreatedWhenTheMarkDoesNotCommit(_ failure: Failure) async throws {
        let store = try PhoneStore.inMemory()
        let id = try await batch(in: store)
        try await store.writer.write { db in try db.execute(sql: failure.sql) }
        var created = false
        #expect(throws: DatabaseError.self) {
            try store.withCurrentBatch(id) { _ in created = true }
        }
        #expect(!created)
        #expect(try mark(id, store.writer) == 0)
    }

    @Test func theMarkIsDurableBeforeTheTransportIsCreated() async throws {
        let database = try TempDatabase()
        let store = try database.open()
        let id = try await batch(in: store)
        let other = try DatabaseQueue(path: database.path)
        let seen = try store.withCurrentBatch(id) { _ in try mark(id, other) }
        #expect(seen == 1, "another connection, as a relaunch would, already reads the mark")
    }

    @Test func aTransportThatCouldNotBeCreatedLeavesNoMark() async throws {
        let store = try PhoneStore.inMemory()
        let id = try await batch(in: store)
        #expect(throws: Refused.self) { try store.withCurrentBatch(id) { _ -> Int in throw Refused() } }
        #expect(try mark(id, store.writer) == 0)
    }

    /// The window of a rescued batch starts when its old task is cancelled, however long that takes.
    @Test func aPendingCancellationHoldsADeleteAcrossARelaunchUntilItsWindowHasRun() async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        var store = try database.open(clock: clock)
        let id = try await batch(in: store)
        _ = try store.withCurrentBatch(id) { $0 }
        try await store.acknowledgeBatch(id, cancellingUpload: true)
        let delete = try await store.deleteLocally(.day(day1)).id.rawValue
        try store.close()

        clock.set(clock.now.addingTimeInterval(PhoneStore.landingWindow * 10))
        store = try database.open(clock: clock)
        #expect(try await store.pendingCancellations() == [id])
        let held = clock.now.addingTimeInterval(PhoneStore.landingWindow)
        #expect(try await store.landingDeadline(beforeDelete: delete) == held)
        try await store.markInFlight(delete)
        #expect(try await store.acknowledgeDelete(delete, hubDeleted: 0) == held)

        try await store.cancelledHandoff(id)
        #expect(try await store.pendingCancellations().isEmpty)
        clock.set(held)
        #expect(try await store.acknowledgeDelete(delete, hubDeleted: 1) == nil)
    }
}
