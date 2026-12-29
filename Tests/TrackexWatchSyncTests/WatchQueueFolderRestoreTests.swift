import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// #88: an older copy of the whole queue folder comes back. The witness is outside the folder, so opening knows before
/// a number is used again. Synthetic points only.
@Suite struct WatchQueueFolderRestoreTests {
    /// `kept`: the witness stayed. `absent`: the copy is from an earlier build, or opens in a new container.
    enum Witness: CaseIterable { case kept, absent }

    /// The phone committed 1 and 2; the folder is from just after 1 was acknowledged, or from before anything was
    /// sealed. One new point then stands at 2 against the phone's 2, two of them at 3 against 2.
    struct Rollback: CustomTestStringConvertible {
        var witness: Witness
        var blankCopy: Bool
        var newPoints: Int
        var staleAckFirst: Bool

        var testDescription: String { "\(witness) blank=\(blankCopy) new=\(newPoints) staleFirst=\(staleAckFirst)" }

        static var all: [Rollback] {
            var all: [Rollback] = []
            for witness in Witness.allCases {
                for blank in [false, true] {
                    for count in [1, 2] {
                        all.append(Rollback(witness: witness, blankCopy: blank, newPoints: count, staleAckFirst: false))
                        all.append(Rollback(witness: witness, blankCopy: blank, newPoints: count, staleAckFirst: true))
                    }
                }
            }
            return all
        }
    }

    @Test(arguments: Rollback.all)
    func everyNewPointSurvivesARestoredFolderExactlyOnce(_ rollback: Rollback) async throws {
        let h = try await ReceiverHarness(witnessed: true)
        try await h.launchPhone()
        var copy = h.watchStorage.copyFolder()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        if !rollback.blankCopy { copy = h.watchStorage.copyFolder() }
        try await h.transfer(try await h.seal([watchPoint(10)]))
        try await h.deliverLatestContext()
        let install = await h.watch.installID

        h.watchStorage.restore(copy)
        if rollback.witness == .absent { h.watchStorage.setWitness(nil) }
        try h.restartWatch()
        let opened = await h.watch.installID
        #expect((opened == install) == (rollback.witness == .kept))
        // The phone's context still acknowledges 2 of the old install.
        if rollback.staleAckFirst { try await h.deliverLatestContext() }
        var sent: [WatchBatch] = []
        for index in 0..<rollback.newPoints { sent.append(try await h.seal([watchPoint(100 + index * 10)])) }
        // With the witness the counter goes on from 2. Without it, only the new install keeps the numbers apart.
        let counter = rollback.witness == .kept ? 2 : (rollback.blankCopy ? 0 : 1)
        #expect(sent.map(\.seq) == (1...rollback.newPoints).map { counter + $0 })
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs == sent.map(\.seq), "an old acknowledgement deletes nothing new")

        try h.restartWatch()
        #expect(await h.watch.installID == opened, "renewed once")
        // The reply to the first transfer is lost, so everything goes again.
        try await h.resendUnacknowledged()
        try await h.resendUnacknowledged()
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        let expected = [0, 10] + (0..<rollback.newPoints).map { 100 + $0 * 10 }
        #expect(try await h.pending().map(\.timestamp).sorted() == expected.map { watchPoint($0).timestamp })
    }

    /// A queue of an earlier build has no witness: blank, or with batches 2 and 3 waiting and a point pending.
    private func legacy(blank: Bool) async throws -> (persistence: MemoryPersistence, install: UUID) {
        let persistence = MemoryPersistence(witnessed: true)
        let queue = try WatchBatchQueue(persistence: persistence)
        let install = await queue.installID
        if !blank {
            for second in 0..<3 {
                try await queue.append([watchPoint(second)])
                try await queue.seal()
            }
            try await queue.acknowledge(WatchAck(installID: install, ackedSeq: 1))
            try await queue.append([watchPoint(9)])
        }
        persistence.setWitness(nil)
        return (persistence, install)
    }

    @Test(arguments: [false, true])
    func aQueueWithoutAWitnessRenewsOnceAndKeepsItsBatchesAndFloor(blank: Bool) async throws {
        let (persistence, install) = try await legacy(blank: blank)
        let batchWrites = persistence.batchWrites
        let queue = try WatchBatchQueue(persistence: persistence)
        let renewed = await queue.installID
        #expect(renewed != install)
        #expect(await queue.lastSeq == (blank ? 0 : 3))
        #expect(await queue.floor == (blank ? 0 : 1))
        #expect(await queue.unacknowledgedSeqs == (blank ? [] : [2, 3]))
        #expect(await queue.pendingPointCount == (blank ? 0 : 1))
        #expect(persistence.batchWrites == batchWrites)
        #expect(try await queue.acknowledge(WatchAck(installID: install, ackedSeq: 3)) == 0)

        let writes = (persistence.mainWrites, persistence.witnessWrites)
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.installID == renewed)
        #expect(persistence.mainWrites == writes.0 && persistence.witnessWrites == writes.1)
        // An upgrade loses nothing, so no break is owed.
        #expect(try await reopened.seal().flatMap(\.points).allSatisfy { !$0.breakBefore })
    }

    @Test(arguments: [false, true])
    func aRenewalCutOffAtAnyWriteKeepsTheBatches(blank: Bool) async throws {
        var stop = 0
        while true {
            let (persistence, install) = try await legacy(blank: blank)
            persistence.failWrites(after: stop)
            let opened = (try? WatchBatchQueue(persistence: persistence)) != nil
            persistence.failWrites(after: nil)
            let queue = try WatchBatchQueue(persistence: persistence)
            #expect(await queue.installID != install, "stopped after \(stop) writes")
            #expect(await queue.unacknowledgedSeqs == (blank ? [] : [2, 3]))
            #expect(await queue.pendingPointCount == (blank ? 0 : 1))
            let current = await queue.installID
            #expect(try persistence.loadWitness()?.installID == current)
            if opened { break }
            stop += 1
        }
        #expect(stop == 2, "the main value, then the witness")
    }

    /// A seal that stops at any write never returns a number the witness does not cover after the next opening.
    @Test func aSealCutOffAtAnyWriteNeverReusesAReturnedNumber() async throws {
        var stop = 0
        while true {
            let persistence = MemoryPersistence(witnessed: true)
            let queue = try WatchBatchQueue(persistence: persistence)
            let install = await queue.installID
            try await queue.append([watchPoint(0)])
            persistence.failWrites(after: stop)
            let sealed = (try? await queue.seal()) != nil
            persistence.failWrites(after: nil)
            let reopened = try WatchBatchQueue(persistence: persistence)
            #expect(await reopened.installID == install, "stopped after \(stop) writes")
            #expect(await reopened.unacknowledgedPointCount == 1)
            let lastSeq = await reopened.lastSeq
            #expect(try persistence.loadWitness() == WatchQueueWitness(installID: install, lastSeq: lastSeq))
            if sealed { break }
            stop += 1
        }
        #expect(stop == 4, "the batch, the main value, the mark and the witness")
    }

    @Test func anOrdinaryRestartAndAnEqualAcknowledgementKeepTheInstall() async throws {
        let persistence = MemoryPersistence(witnessed: true)
        let queue = try WatchBatchQueue(persistence: persistence)
        let install = await queue.installID
        try await queue.append([watchPoint(0)])
        try await queue.seal()
        let witnessed = persistence.witnessWrites
        try await queue.append([watchPoint(1)])
        #expect(persistence.witnessWrites == witnessed, "an append is one write")
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(try await reopened.acknowledge(WatchAck(installID: install, ackedSeq: 1)) == 1)
        #expect(await reopened.installID == install)
        #expect(persistence.witnessWrites == witnessed)
    }

    /// The copy is from before the queue renewed its install: its numbers under that install are unknown.
    @Test func aCopyOfAnEarlierInstallIsRenewedAndOwesABreak() async throws {
        let persistence = MemoryPersistence(witnessed: true)
        let queue = try WatchBatchQueue(persistence: persistence)
        let first = await queue.installID
        try await queue.append([watchPoint(0)])
        try await queue.seal()
        let copy = persistence.copyFolder()
        try await queue.acknowledge(WatchAck(installID: first, ackedSeq: 9))
        let second = await queue.installID
        #expect(second != first)

        persistence.restore(copy)
        let restored = try WatchBatchQueue(persistence: persistence)
        let third = await restored.installID
        #expect(third != first && third != second)
        #expect(await restored.unacknowledgedSeqs == [1])
        try await restored.append([watchPoint(10)])
        #expect(try await restored.seal().flatMap(\.points).map(\.breakBefore) == [true])
    }

    /// A restored batch that a newer zone covers wholly is dropped, never sent, and so is the checkpoint's position.
    @Test func aRestoredBatchInsideACurrentZoneIsNeverSent() async throws {
        let persistence = MemoryPersistence(witnessed: true)
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(50)], filterState: ZoneFilterState(previousRaw: watchPoint(50), held: watchPoint(50)))
        try await queue.seal()
        let copy = persistence.copyFolder()
        try await queue.append([watchPoint(500)])
        try await queue.seal()
        persistence.restore(copy)

        let zone = ZoneCircle(centre: watchPoint(50).coordinate, radiusMetres: 20)
        let restored = try WatchBatchQueue(persistence: persistence)
        try await restored.reconcile(zones: [zone])
        #expect(await restored.batchesToSend(outstanding: []).isEmpty)
        #expect(persistence.storedBatchSeqs.isEmpty)
        #expect(await restored.floor == 2)
        #expect(await restored.filterState(orStored: ZoneFilterState()).held == nil)
    }

    /// On files: the folder is copied whole, put back, and opened beside a new container's missing witness.
    @Test func theWitnessIsAFileOutsideTheQueueFolder() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("trackex-witness-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("queue"), copy = root.appendingPathComponent("copy")
        let witness = root.appendingPathComponent("witness.json")
        let main = folder.appendingPathComponent("sync.json")
        let persistence = FileWatchSyncPersistence(url: main, witness: witness)
        let queue = try WatchBatchQueue(persistence: persistence)
        let install = await queue.installID
        try await queue.append([watchPoint(0)])
        try await queue.seal()
        try files.copyItem(at: folder, to: copy)
        try await queue.append([watchPoint(1)])
        try await queue.seal()
        #expect(try persistence.loadWitness() == WatchQueueWitness(installID: install, lastSeq: 2))
        #expect(try witness.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        try files.removeItem(at: folder)
        try files.copyItem(at: copy, to: folder)
        let restored = try WatchBatchQueue(persistence: persistence)
        #expect(await restored.installID == install)
        #expect(await restored.lastSeq == 2)

        let fresh = FileWatchSyncPersistence(url: main, witness: root.appendingPathComponent("fresh/witness.json"))
        let moved = try WatchBatchQueue(persistence: fresh)
        let renewed = await moved.installID
        #expect(renewed != install)
        #expect(await moved.unacknowledgedSeqs == [1])
        let again = try WatchBatchQueue(persistence: fresh)
        #expect(await again.installID == renewed)

        try Data("x".utf8).write(to: witness)
        #expect(try persistence.loadWitness() == nil, "not a witness counts as none")
    }
}
