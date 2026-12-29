import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// One write transaction commits several Watch batches when it closes a gap or raises the floor. `FaultProbe` fails
/// the first time a step is reached, which is in the first batch; these abort in the later ones too, and compare every
/// row of the store.
@Suite struct HeldBatchRollbackTests {
    enum Release: CaseIterable, Sendable {
        /// Batch 2 closes the gap below the held batches 3 and 4.
        case gapClosingCommit
        /// The floor at 4 releases held batch 3 below it and 5 following on; 7 stays held.
        case floor

        var held: [Int] { self == .floor ? [3, 5, 7] : [3, 4] }
        /// How many batches the transaction writes and records.
        var written: Int { self == .floor ? 2 : 3 }
        /// The last held batch the transaction removes and writes, and the acknowledgement it ends at.
        var last: Int { self == .floor ? 5 : 4 }

        func run(_ store: PhoneStore) async throws -> PointSinkReceipt {
            switch self {
            case .gapClosingCommit:
                try await store.pointSink.commit(batch(2), origin: watchOrigin(2), endOfStream: false)
            case .floor:
                try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4)
            }
        }
    }

    private static func batch(_ seq: Int) -> [Point] {
        var points = track(from: Double(seq) * 100, count: 4, startMetres: Double(seq) * 100, source: .watch)
        points[1].event = .arrived
        return points
    }

    /// Counts the steps reached and aborts at the one numbered `failAt`, from 0.
    private final class StepSequence: Sendable {
        private let seen = Mutex<[StoreStep]>([])
        let failAt: Int?

        init(failAt: Int? = nil) { self.failAt = failAt }

        var steps: [StoreStep] { seen.withLock { $0 } }

        var hook: @Sendable (StoreStep) throws -> Void {
            { [self] step in
                let index = seen.withLock { steps in
                    steps.append(step)
                    return steps.count - 1
                }
                if index == failAt { throw InjectedAbort(step: step) }
            }
        }
    }

    /// Batch 1 committed and the release's batches held above the gap at 2.
    private func seeded(_ release: Release) async throws -> TempDatabase {
        let db = try TempDatabase()
        let store = try db.open()
        for seq in [1] + release.held {
            let receipt = try await store.pointSink.commit(Self.batch(seq), origin: watchOrigin(seq), endOfStream: false)
            #expect(receipt.ackedSeq == 1)
        }
        #expect(try store.rowCount("watch_held") == release.held.count)
        return db
    }

    /// Every row of every table. The JSON columns are written with sorted keys, so two stores given the same writes
    /// compare equal whatever order the encoder chose.
    private func contents(_ store: PhoneStore) throws -> [String: [String]] {
        try store.writer.read { db in
            var result = try StoreContents.rows(db)
            for (table, column, key) in [("filter_state", "state", "stream"), ("watch_held", "points", "seq")] {
                result[table] = try Row.fetchAll(db, sql: "SELECT \(key), \(column) FROM \(table) ORDER BY \(key)").map { row in
                    // The key is text in one table and a number in the other.
                    let name = (row[key] as DatabaseValue).description
                    let json = try JSONSerialization.jsonObject(with: row[column] as Data)
                    let sorted = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
                    let text = try #require(String(bytes: sorted, encoding: .utf8))
                    return "\(name) | \(text)"
                }
            }
            return result
        }
    }

    /// The receipt, the rows and the order of steps of a release that nothing interrupts.
    private struct Outcome {
        var receipt: PointSinkReceipt
        var rows: [String: [String]]
        var steps: [StoreStep]
    }

    private func uninterrupted(_ release: Release) async throws -> Outcome {
        let db = try await seeded(release)
        let sequence = StepSequence()
        let store = try db.open(fault: sequence.hook)
        let receipt = try await release.run(store)
        #expect(receipt.ackedSeq == (release == .floor ? 5 : 4))
        #expect(receipt.stored == 4 * release.written)
        return Outcome(receipt: receipt, rows: try contents(store), steps: sequence.steps)
    }

    /// The store reopens as it was, and the retry ends where the uninterrupted release did.
    private func expectRollbackAndRetry(
        _ db: TempDatabase, _ release: Release, before: [String: [String]],
        parity: Outcome, _ at: String
    ) async throws {
        let reopened = try db.open()
        #expect(try contents(reopened) == before, "rolled back: \(at)")
        #expect(try await release.run(reopened) == parity.receipt, "retry: \(at)")
        #expect(try contents(db.open()) == parity.rows, "retry: \(at)")
    }

    @Test(arguments: Release.allCases)
    func aReleaseAbortedAtAnyOccurrenceOfAnyStepRollsBackEveryBatch(release: Release) async throws {
        let parity = try await uninterrupted(release)
        // Without these the loop would never reach a later batch.
        #expect(parity.steps.filter { $0 == .pointsWritten }.count == release.written)
        #expect(parity.steps.filter { $0 == .batchRecorded }.count == release.written)
        #expect(parity.steps.filter { $0 == .ackedSeqWritten }.count == 3)

        for index in parity.steps.indices {
            let db = try await seeded(release)
            let before = try contents(db.open())
            let step = parity.steps[index]
            do {
                let store = try db.open(fault: StepSequence(failAt: index).hook)
                await #expect(throws: InjectedAbort(step: step)) { _ = try await release.run(store) }
            }
            try await expectRollbackAndRetry(db, release, before: before, parity: parity, "step \(index), \(step)")
        }
    }

    /// The writes of the last held batch: its removal from the held rows (which has no `StoreStep`), its first point
    /// and the acknowledgement that covers it. A trigger fails each statement itself.
    enum LaterWrite: CaseIterable, Sendable {
        case removal, point, acknowledgement

        func trigger(_ release: Release) -> String {
            let condition = switch self {
            case .removal: "BEFORE DELETE ON watch_held WHEN OLD.seq = \(release.last)"
            case .point:
                "BEFORE INSERT ON point WHEN NEW.t_ms = \(batch(release.last)[0].timestamp.storeMilliseconds)"
            case .acknowledgement: "BEFORE UPDATE ON watch_ack WHEN NEW.acked_seq = \(release.last)"
            }
            return "CREATE TEMP TRIGGER injected \(condition) BEGIN SELECT RAISE(ABORT, 'injected'); END"
        }
    }

    @Test(arguments: Release.allCases, LaterWrite.allCases)
    func aFailedWriteOfTheLastHeldBatchRollsBackEveryBatch(release: Release, write: LaterWrite) async throws {
        let parity = try await uninterrupted(release)
        let db = try await seeded(release)
        let before = try contents(db.open())
        do {
            let sequence = StepSequence()
            let store = try db.open(fault: sequence.hook)
            // A temporary trigger lives only on this connection.
            try await store.writer.write { db in try db.execute(sql: write.trigger(release)) }
            let error = await #expect(throws: DatabaseError.self) { _ = try await release.run(store) }
            #expect(error?.message == "injected")
            #expect(sequence.steps.contains(.batchRecorded), "an earlier batch was written first")
        }
        try await expectRollbackAndRetry(db, release, before: before, parity: parity, "\(write)")
    }
}
