import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// Residual store edges (#36): a held batch's own end-of-stream flag, and quarantined batches left empty by a
/// deletion or an import undo.
@Suite struct StoreResidualTests {
    @Test func aHeldBatchKeepsItsOwnEndOfStreamFlag() async throws {
        let store = try PhoneStore.inMemory()
        let key = WatchBatchKey(installID: UUID(), seq: 2)
        let points = track(from: 100, count: 2, source: .watch)
        let taken = try await store.writer.write { db -> [Bool?] in
            var flags: [Bool?] = []
            for (seq, flag) in [(2, false), (3, true)] {
                let key = WatchBatchKey(installID: key.installID, seq: seq)
                let held = HeldBatch(points: points, breakAfter: false, endOfStream: flag)
                _ = try HeldBatchRows.hold(key, received: held, nowMs: 0, acceptance: nil, db)
                flags.append(try HeldBatchRows.take(key, db)?.batch.endOfStream)
            }
            return flags
        }
        #expect(taken == [false, true])
    }

    @Test func aDeletionPrunesAQuarantinedBatchItEmptiesAndClearsTheRefusal() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.quarantine(batch.id, errorCode: "invalid_body")
        #expect(try await store.outboxStatus().quarantinedOperations == 1)
        _ = try await store.deleteLocally(.day(day1))
        let status = try await store.outboxStatus()
        #expect(status.quarantinedOperations == 0)
        #expect(status.quarantinedPoints == 0)
        #expect(status.quarantineReasons.isEmpty)
    }

    @Test func anImportUndoPrunesAQuarantinedBatchItEmpties() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(track(from: 1_000, count: 3, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.quarantine(batch.id, errorCode: "invalid_body")
        let run = try #require(try await store.importRuns().first)
        try await store.undoImport(run.id)
        let status = try await store.outboxStatus()
        #expect(status.quarantinedOperations == 0)
        #expect(status.quarantineReasons.isEmpty)
    }
}
