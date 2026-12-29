import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// An older copy of the Watch's queue comes back with a counter one or more behind the phone, and the Watch seals new
/// fixes under numbers the phone has committed. `WatchQueueRepairTests` covers a counter still behind the
/// acknowledgement when the Watch reads it; here it has caught up, so the Watch cannot tell. Every new fix must be
/// stored, once. Synthetic points only.
@Suite struct ReusedNumberTests {
    /// The phone holds batches 1 and 2 (fixes 0 and 1); the Watch is back at the copy from just after batch 1 was
    /// acknowledged.
    private func rolledBack() async throws -> ReceiverHarness {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let olderCopy = try #require(try h.watchStorage.load())
        try await h.transfer(try await h.seal([watchPoint(1)]))
        try await h.deliverLatestContext()
        h.watchStorage.setMain(olderCopy)
        try h.restartWatch()
        return h
    }

    /// The stored Watch fixes; the rim points a zone's edge adds are left out.
    private func storedSeconds(_ h: ReceiverHarness) async throws -> [Int] {
        try await h.pending().filter { !$0.synthetic }.map { Int($0.timestamp.timeIntervalSince(watchPoint(0).timestamp)) }
    }

    @Test func aNewBatchUnderTheAcknowledgedNumberIsStoredOnce() async throws {
        let h = try await rolledBack()
        let reused = try await h.seal([watchPoint(100)])
        #expect(reused.seq == 2)
        let receipt = try await h.transfer(reused)
        #expect(receipt.stored == 1 && !receipt.repeatedBatch && receipt.ackedSeq == 2)
        // The acknowledgement is lost: both apps start again and the batch is sent again.
        try h.restartWatch()
        try h.relaunchPhone()
        try await h.launchPhone()
        for batch in await h.watch.batchesToSend(outstanding: []) {
            #expect(try await h.transfer(batch).repeatedBatch)
        }
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await storedSeconds(h) == [0, 1, 100])
        // The queue goes on from there.
        try await h.transfer(try await h.seal([watchPoint(101)]))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await storedSeconds(h) == [0, 1, 100, 101])
    }

    /// The acknowledgement of the old batch 2 reaches the Watch while the new one is on its way, so the Watch deletes
    /// its copy first.
    @Test func anAcknowledgementAheadOfTheTransferLosesNothing() async throws {
        let h = try await rolledBack()
        let reused = try await h.seal([watchPoint(100)])
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        try await h.transfer(reused)
        #expect(try await storedSeconds(h) == [0, 1, 100])
    }

    @Test func aCounterThatWentPastTheAcknowledgementLosesNothing() async throws {
        let h = try await rolledBack()
        let batches = [try await h.seal([watchPoint(100)]), try await h.seal([watchPoint(101)])]
        #expect(batches.map(\.seq) == [2, 3])
        for batch in batches { try await h.transfer(batch) }
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await storedSeconds(h) == [0, 1, 100, 101])
    }

    /// The copy still held a fix that went out in the old batch 2: the new batch 2 carries it again beside a new one.
    @Test func aFixTheOldBatchHeldIsNotStoredAgain() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.watch.append([watchPoint(0)])
        let olderCopy = try #require(try h.watchStorage.load())
        try await h.transfer(try #require(try await h.watch.seal().first))
        h.watchStorage.setMain(olderCopy)
        h.watchStorage.setBatch(nil, seq: 1)
        try h.restartWatch()
        let receipt = try await h.transfer(try await h.seal([watchPoint(100)]))
        #expect(receipt.stored == 1 && receipt.duplicates == 0)
        #expect(try await storedSeconds(h) == [0, 100])
    }

    /// A plain repeat stays one: a fix the first copy lost to a zone does not come in with the second after the zone
    /// is gone.
    @Test func aRepeatAddsNoFixAZoneTook() async throws {
        let covering = watchPoint(50, lat: 51)
        let circle = ZoneCircle(centre: covering.coordinate, radiusMetres: 150)
        let h = try await ReceiverHarness(zones: [circle])
        try await h.launchPhone()
        let batch = try await h.seal([watchPoint(0), covering])
        let first = try await h.transfer(batch)
        #expect(first.droppedInZone == 1)
        for zone in try await h.phone.store.zoneStore.zones() { try await h.phone.store.zoneStore.remove(id: zone.id) }
        #expect(try await h.transfer(batch).repeatedBatch)
        #expect(try await storedSeconds(h) == [0])
    }

    /// The zones apply to a reused number as to any other batch.
    @Test func aNewFixInsideAZoneIsDropped() async throws {
        let h = try await rolledBack()
        let covering = watchPoint(100, lat: 51)
        let circle = ZoneCircle(centre: covering.coordinate, radiusMetres: 150)
        try await h.phone.store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
        let receipt = try await h.transfer(try await h.seal([covering]))
        #expect(receipt.droppedInZone == 1 && !receipt.repeatedBatch)
        #expect(try await storedSeconds(h) == [0, 1])
    }
}
