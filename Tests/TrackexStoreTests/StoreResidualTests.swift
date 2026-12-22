import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// Residual store edges (#36): an upgrade cut off after the zone records migration, a held batch's own
/// end-of-stream flag, and quarantined batches left empty by a deletion or an import undo.
@Suite struct StoreResidualTests {
    struct Interrupted: Error {}

    @Test func anEmptyUpgradedStoreStaysNotFreshWhenTheUpgradeIsCutOffAfterTheZoneRecords() throws {
        let temporary = try TempDatabase()
        do {
            let queue = try DatabaseQueue(path: temporary.path)
            try Schema.migrator.migrate(queue, upTo: "0010-watch-held")
        }
        // Pending are 0011...: the zone records migration (0016) is the sixth, so index 6 is the one after it.
        let pending = Schema.migrationIdentifiers.drop { $0 != "0010-watch-held" }.dropFirst()
        let cut = try #require(pending.firstIndex(of: Schema.zoneRecordsMigration)) - pending.startIndex + 1
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: temporary.path, migrationCommit: { index in
                if index == cut { throw Interrupted() }
            })
        }
        let reopened = try temporary.open()
        #expect(try reopened.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try !reopened.isFreshInstall())
    }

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
