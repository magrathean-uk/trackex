import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Import undo, the repeat of deletions after a hub restore, the split of a refused batch and Send again each make
/// several writes that depend on one another. Each is stopped at every one of them by a trigger that raises an error
/// there; the reopened store must hold what it held before, and the retry must end where an undisturbed run does.
@Suite struct AbortedTransactionTests {
    enum Change: CaseIterable, Sendable {
        case undoImport, observeHubStore, splitRefusedBatch, requeueQuarantined

        /// The writes that make it up, as trigger events.
        var writes: [String] {
            switch self {
            case .undoImport:
                ["INSERT ON outbox_operation", "DELETE ON pending_upload", "DELETE ON outbox_operation",
                 "UPDATE ON filter_state", "UPDATE OF undone_ms ON import_run"]
            case .observeHubStore:
                ["UPDATE ON hub_store_mark", "INSERT ON outbox_operation", "UPDATE ON tombstone",
                 "UPDATE ON outbox_operation", "UPDATE ON rules_revision"]
            case .splitRefusedBatch:
                ["UPDATE OF split_count ON outbox_operation", "INSERT ON outbox_operation", "UPDATE ON pending_upload",
                 "UPDATE OF state ON outbox_operation"]
            case .requeueQuarantined:
                ["INSERT ON outbox_operation", "UPDATE ON pending_upload", "UPDATE ON outbox_operation"]
            }
        }
    }

    struct Stop: Sendable, CustomTestStringConvertible {
        let change: Change
        let write: String
        var testDescription: String { "\(change): \(write)" }

        static let all = Change.allCases.flatMap { change in
            change.writes.map { Stop(change: change, write: $0) }
        }
    }

    private static let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400))

    /// Brings a new store to where `change` has something to do at each of its writes.
    private func prepare(_ change: Change, _ store: PhoneStore) async throws {
        _ = try await store.pointSink.commit(track(from: 0, count: 5), origin: .phone, endOfStream: true)
        let sink = store.pointSink.importing(.gpx, title: "a.gpx")
        switch change {
        case .undoImport:
            let batch = try #require(try await store.formBatch())
            try await store.quarantine(batch.id, errorCode: "invalid_body")
            _ = try await sink.commit(track(from: 1_000, count: 3, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
            _ = try #require(try await store.formBatch())
            // The import was cut off inside its second track, which leaves that track's last point held.
            _ = try await sink.commit(track(from: 2_000, count: 3, source: .gpx), origin: .gpx(routeID: "a#1"), endOfStream: false)
        case .observeHubStore:
            _ = try await sink.commit(track(from: 1_000, count: 3, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
            try await store.undoImport(try #require(try await store.importRuns().first).id)
            _ = try await store.deleteLocally(.day(day1))
            for delete in try await store.pendingDeletes() {
                try await store.markInFlight(delete.id)
                try await store.acknowledgeDelete(delete.id, hubDeleted: 1)
            }
            try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 4), requestedAt: Self.clock.now)
        case .splitRefusedBatch:
            _ = try #require(try await store.formBatch())
        case .requeueQuarantined:
            try await store.quarantine(try #require(try await store.formBatch()).id, errorCode: "invalid_body")
        }
    }

    private func run(_ change: Change, _ store: PhoneStore) async throws {
        switch change {
        case .undoImport:
            let run = try #require(try await store.importRuns().first)
            #expect(try await store.undoImport(run.id) == 5)
        case .observeHubStore:
            let restored = HubStoreMark(instance: "aa", deletions: 2)
            #expect(try await store.observeHubStore(restored, requestedAt: Self.clock.now.addingTimeInterval(1)))
        case .splitRefusedBatch:
            let batch = try #require(try await store.operations().first)
            #expect(try await store.splitRefusedBatch(batch.id))
        case .requeueQuarantined:
            #expect(try await store.requeueQuarantined() == 1)
        }
    }

    @Test(arguments: Stop.all)
    func anAbortAtAnyWriteLeavesNothingAndARetryDoesEverything(stop: Stop) async throws {
        let database = try TempDatabase(), undisturbed = try TempDatabase()
        do {
            let store = try database.open(clock: Self.clock)
            try await prepare(stop.change, store)
            try store.close()
        }
        try FileManager.default.copyItem(atPath: database.path, toPath: undisturbed.path)
        let before = try StoreContents.read(at: database.path).rows

        do {
            let store = try database.open(clock: Self.clock)
            // A temporary trigger lives as long as this connection.
            try await store.writer.write { db in
                try db.execute(sql: "CREATE TEMP TRIGGER stop BEFORE \(stop.write) BEGIN SELECT RAISE(ABORT, 'stopped'); END")
            }
            await #expect(throws: DatabaseError.self) { try await attempt(stop.change, store) }
            try store.close()
        }
        #expect(try StoreContents.read(at: database.path).rows == before)

        for path in [database.path, undisturbed.path] {
            let store = try PhoneStore(path: path, clock: Self.clock.function)
            try await run(stop.change, store)
            try store.close()
        }
        let after = try StoreContents.read(at: database.path).rows
        #expect(after != before)
        let expected = try StoreContents.read(at: undisturbed.path).rows
        #expect(after == expected)
    }

    /// `run` without its expectations, for the attempt that is stopped.
    private func attempt(_ change: Change, _ store: PhoneStore) async throws {
        switch change {
        case .undoImport: try await store.undoImport(try #require(try await store.importRuns().first).id)
        case .observeHubStore:
            try await store.observeHubStore(
                HubStoreMark(instance: "aa", deletions: 2), requestedAt: Self.clock.now.addingTimeInterval(1))
        case .splitRefusedBatch: _ = try await store.splitRefusedBatch(try #require(try await store.operations().first).id)
        case .requeueQuarantined: _ = try await store.requeueQuarantined()
        }
    }
}
