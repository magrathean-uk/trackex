import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// The held Watch batch and the reserved upload of a released store, after an upgrade cut off part way.
@Suite struct RestoreInterruptionTests {
    struct Interrupted: Error {}

    private func interruptedStore(_ release: ReleasedSchema, cutoff: Int) throws -> TempDatabase {
        let database = try TempDatabase()
        try release.makeStore(at: database.path)
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: database.path, migrationCommit: { index in
                if index == cutoff { throw Interrupted() }
            })
        }
        return database
    }

    private func pendingCutoffs(_ release: ReleasedSchema) -> Range<Int> {
        0..<(Schema.migrationIdentifiers.count - release.migrations.count)
    }

    private func late() -> TestClock {
        TestClock(Date(storeMilliseconds: ReleasedSchema.heldReceivedMs)
            .addingTimeInterval(GRDBPointSink.heldLimit + 1))
    }

    /// A recent held batch waits for its gap; once overdue it is written with a break and queued, one time only.
    /// `overdueAtOnce`: the start that finishes the upgrade is already past the limit.
    @Test(arguments: ReleasedSchema.all, [false, true])
    func aHeldBatchSurvivesAnInterruptedUpgradeAndIsReleasedWhenOverdue(
        release: ReleasedSchema, overdueAtOnce: Bool
    ) async throws {
        for cutoff in pendingCutoffs(release) {
            let database = try interruptedStore(release, cutoff: cutoff)
            if !overdueAtOnce {
                let store = try database.open()
                #expect(try store.rowCount("watch_held") == 1, "cutoff \(cutoff)")
                #expect(try store.rowCount("point") == 4, "cutoff \(cutoff)")
                #expect(try store.rowCount("pending_upload") == 3, "cutoff \(cutoff)")
                #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 7)
            }
            for _ in 0..<2 {
                let store = try database.open(clock: late())
                #expect(try store.rowCount("watch_held") == 0, "cutoff \(cutoff)")
                #expect(try store.rowCount("point") == 5, "cutoff \(cutoff)")
                #expect(try store.rowCount("pending_upload") == 4, "cutoff \(cutoff)")
                // Batch 8 never arrived, so the acknowledgement stays below it.
                #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 7)
                let released = try await store.pendingPoints().filter {
                    $0.timestamp == makePoint(900, source: .watch).timestamp
                }
                #expect(released.map(\.breakBefore) == [true], "cutoff \(cutoff)")
                #expect(released.map(\.uploadDeviceID) == [watchInstall.uuidString], "cutoff \(cutoff)")
            }
            let store = try database.open(clock: late())
            let replay = try await store.pointSink.commit(
                [makePoint(900, source: .watch)], origin: watchOrigin(9), endOfStream: true)
            #expect(replay == PointSinkReceipt(ackedSeq: 7, repeatedBatch: true), "cutoff \(cutoff)")
        }
    }

    /// The position recorded for the reserved upload belongs to the point that upload holds.
    @Test(arguments: ReleasedSchema.all.filter { $0.migrations.contains("0026-managed-input") })
    func theReservedUploadStaysCoherentAfterAnInterruptedUpgrade(release: ReleasedSchema) async throws {
        for cutoff in pendingCutoffs(release) {
            let database = try interruptedStore(release, cutoff: cutoff)
            let store = try database.open()
            let position = HubRecoveryPosition(identity: "history", generation: 2, revision: 7)
            #expect(try await store.managedInputPosition(for: 2) == position, "cutoff \(cutoff)")
            let attempt = try #require(try await store.managedInputAttempt(for: 2))
            #expect(attempt.position == position)
            #expect(attempt.received == (try await store.batchPoints(2)).count, "cutoff \(cutoff)")
            let gaps = try await store.watchPrivacyGapsForBatch(2)
            #expect(gaps.map(\.deviceID) == [watchInstall.uuidString])
            #expect(attempt.watchPrivacyGaps == gaps, "cutoff \(cutoff)")
        }
    }
}
