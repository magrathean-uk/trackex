import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

@Suite struct OutboxTests {
    @Test func sendsBatchesOfAtMostTheIngestMaximumInOrderAndClearsPendingOnOk() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 2500))
        await rig.outbox.flush()

        #expect(await rig.hub.calls == [.ingest(1000), .ingest(1000), .ingest(500)])
        #expect(await rig.hub.stored.count == 2500)
        let status = try await rig.outbox.status()
        #expect(status.pendingPoints == 0)
        #expect(status.queuedOperations == 0)
        #expect(status.lastUploadAt == rig.clock.now)
        #expect(try await rig.store.operations().isEmpty)
    }

    @Test func pointsStayPendingUntilTheHubRepliesOk() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.script(.fail(.malformedReply))
        await rig.outbox.flush()

        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await rig.store.pendingPoints().count == 3)
        let op = try #require(try await rig.store.operations().first)
        #expect(op.state == .inFlight)
        #expect(op.pointCount == 3)
        #expect(try await rig.outbox.status().lastUploadAt == nil)

        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .ingest(3)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func aReplyForAnOlderWatchBodyKeepsTheNewPrivacyGapQueued() async throws {
        let rig = try OutboxRig()
        let install = UUID()
        var interior = outboxTrack(from: 10, count: 1, startMetres: 150)[0]
        interior.source = .watch
        var successor = outboxTrack(from: 30, count: 1, startMetres: 300)[0]
        successor.source = .watch
        let area = ZoneCircle(centre: interior.coordinate, radiusMetres: 20)
        let deletion = try await rig.store.deleteLocally(.area(area))
        try await rig.store.markInFlight(deletion.id.rawValue)
        try await rig.store.acknowledgeDelete(deletion.id.rawValue, hubDeleted: 0)
        _ = try await rig.store.pointSink.commit(
            [successor], origin: .watch(WatchBatchKey(installID: install, seq: 1)), endOfStream: true)

        await rig.hub.hold()
        let upload = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()
        do {
            let receipt = try await rig.store.pointSink.commit(
                [interior], origin: .watch(WatchBatchKey(installID: install, seq: 2)), endOfStream: true)
            #expect(receipt.droppedByTombstone == 1)
        } catch {
            await rig.hub.release()
            await upload.value
            throw error
        }
        await rig.hub.release()
        await upload.value

        let key = try #require(await rig.hub.stored.keys.first)
        let gap = WatchPrivacyGap(deviceID: key.device, afterMilliseconds: interior.timestamp.epochMilliseconds)
        #expect(await rig.hub.submittedWatchPrivacyGaps == [[], [gap]])
        #expect(await rig.hub.stored.count == 1)
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func anUnreachableHubBacksOffAndNothingOvertakesTheFailedOperation() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.script(.fail(.unreachable), .fail(.server(status: 503, code: nil)))
        await rig.outbox.flush()
        #expect(await rig.outbox.nextRetry == rig.clock.now.addingTimeInterval(5))

        // A deletion and newer points queue behind the failed batch.
        _ = try await rig.coordinator().delete(.day(outboxDay2))
        try await rig.commit(outboxTrack(from: 600, count: 2, startMetres: 900))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3)], "a flush during backoff sends nothing")

        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .ingest(3)])
        #expect(await rig.outbox.nextRetry == rig.clock.now.addingTimeInterval(10), "the delay doubles")
        #expect(rig.retries.requested == [5, 10])

        rig.clock.advance(10)
        await rig.outbox.flush()
        // The unreachable send may still land (#91): the delete goes again once it cannot, and the newer points wait.
        #expect(await rig.hub.calls == [.ingest(3), .ingest(3), .ingest(3)])
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .ingest(3), .ingest(3), .deleteDay(outboxDay2), .ingest(2)])
        #expect(await rig.outbox.nextRetry == nil)
        #expect(try await rig.outbox.status() == OutboxStatus(lastUploadAt: rig.clock.now))
    }

    @Test func backoffIsCappedAndClearedByRelaunchAndBackgroundWake() async throws {
        let backoff = OutboxBackoff(initial: 5, maximum: 600)
        #expect((1...10).map { backoff.delay(afterFailures: $0) } == [5, 10, 20, 40, 80, 160, 320, 600, 600, 600])

        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        #expect(await rig.outbox.nextRetry != nil)
        await rig.outbox.flush(trigger: .backgroundSession)
        #expect(await rig.hub.calls == [.ingest(2), .ingest(2)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func aRejectedBatchIsQuarantinedWithItsPointsKeptAndLaterOperationsProceed() async throws {
        let rig = try OutboxRig()
        let first = outboxTrack(from: 0, count: 1) // One point: a larger batch is split first (OutboxQuarantineTests).
        try await rig.commit(first)
        await rig.hub.script(.fail(.rejected(status: 422, code: "invalid_feature", message: "bad")))
        await rig.outbox.flush()
        try await rig.commit(outboxTrack(from: 600, count: 2, startMetres: 900))
        await rig.outbox.flush()

        #expect(await rig.hub.calls == [.ingest(1), .ingest(2)])
        #expect(await rig.hub.stored.count == 2)
        let status = try await rig.outbox.status()
        #expect(status.quarantinedOperations == 1)
        #expect(status.quarantinedPoints == 1)
        #expect(status.pendingPoints == 1)
        #expect(status.queuedOperations == 0)
        #expect(try await rig.store.pendingPoints() == first, "quarantined points are kept, never deleted")
        let op = try #require(try await rig.store.operations().first)
        #expect(op.state == .quarantined)
        #expect(op.errorCode == "invalid_feature")
        #expect(await rig.outbox.nextRetry == nil)
    }

    @Test(arguments: [400, 413, 422])
    func aRefusalQuarantinesAndIsNeverRetried(status: Int) async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.hub.script(.fail(.rejected(status: status, code: "refused", message: "no")))
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedOperations == 1)
        #expect(await rig.outbox.nextRetry == nil)
        rig.clock.advance(600)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.ingest(1)], "a refused operation is never sent again unchanged")
        #expect(try await rig.store.pendingPoints().count == 1)
    }

    @Test(arguments: [408, 425, 429])
    func aBusyReplyBacksOffAndIsSentAgain(status: Int) async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.hub.script(.fail(.rejected(status: status, code: "busy", message: "later")))
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedOperations == 0)
        #expect(await rig.outbox.nextRetry == rig.clock.now.addingTimeInterval(5))

        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(2), .ingest(2)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func aRelaunchResendsTheBatchLeftInFlight() async throws {
        let database = try OutboxDatabase()
        let hub = ScriptedHub()
        do {
            let rig = try OutboxRig(store: database.open(), hub: hub)
            try await rig.commit(outboxTrack(from: 0, count: 4))
            await hub.script(.fail(.unreachable))
            await rig.outbox.flush()
            #expect(try await rig.store.operations().first?.state == .inFlight)
        }
        let relaunched = try OutboxRig(store: database.open(), hub: hub)
        await relaunched.outbox.flush(trigger: .relaunch)
        #expect(await hub.calls == [.ingest(4), .ingest(4)])
        #expect(try await relaunched.store.pendingPoints().isEmpty)
    }

    @Test func newPointsThroughTheFlushingSinkStartAFlush() async throws {
        let rig = try OutboxRig()
        let sink = FlushingPointSink(base: rig.store.pointSink, outbox: rig.outbox)
        let receipt = try await sink.commit(outboxTrack(from: 0, count: 3), origin: .phone, endOfStream: true)
        #expect(receipt.stored == 3)
        try await eventually("the flush after new points") { try await rig.store.pendingPoints().isEmpty }
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await sink.ackedSeq(installID: UUID()) == 0)
    }

    @Test func concurrentFlushesCoalesceAndSendEachOperationOnce() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.hold()
        let first = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()
        let second = Task { await rig.outbox.flush() }
        let third = Task { await rig.outbox.flush() }
        await rig.hub.release()
        await first.value
        await second.value
        await third.value
        #expect(await rig.hub.calls == [.ingest(3)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func statusUpdatesEmitTheCurrentStatusThenChanges() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        var updates = rig.outbox.statusUpdates().makeAsyncIterator()
        #expect(await updates.next()?.pendingPoints == 3)
        await rig.outbox.flush()
        var last: OutboxStatus?
        while let status = await updates.next() {
            last = status
            if status.pendingPoints == 0 { break }
        }
        #expect(last?.pendingPoints == 0)
        #expect(last?.lastUploadAt == rig.clock.now)
    }

    @Test func aQueuedBatchADeletionEmptiesIsDroppedWithoutAnUpload() async throws {
        let box = RigBox()
        let rig = try OutboxRig { step in
            guard case .batchFormed = step, let rig = box.rig else { return }
            _ = try await rig.coordinator().delete(.day(outboxDay1))
        }
        box.rig = rig
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.outbox.flush()

        #expect(await rig.hub.calls == [.deleteDay(outboxDay1)], "no ingest for the emptied batch")
        #expect(try await rig.outbox.status() == OutboxStatus(lastUploadAt: rig.clock.now))
    }

    @Test func anInFlightBatchADeletionEmptiesIsAcknowledgedLocallyWithoutAnUpload() async throws {
        let box = RigBox()
        let rig = try OutboxRig { step in
            guard case .inFlight(let id) = step, let rig = box.rig,
                  try await rig.store.operation(id)?.kind == .batch else { return }
            _ = try await rig.coordinator().delete(.day(outboxDay1))
        }
        box.rig = rig
        try await rig.commit(outboxTrack(from: 0, count: 3))
        let batch = try #require(try await rig.store.formBatch())
        await rig.outbox.flush()

        #expect(await rig.hub.calls == [.deleteDay(outboxDay1)], "no ingest for the emptied batch")
        let op = try #require(try await rig.store.operation(batch.id))
        #expect(op.state == .acknowledged)
        #expect(op.pointCount == 0)
        #expect(try await rig.outbox.status().queuedOperations == 0)
    }

    @Test func anInFlightBatchEmptiedAfterAFailedSendIsAcknowledgedLocallyOnTheRetry() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        let batch = try #require(try await rig.store.operations().first)
        #expect(batch.state == .inFlight)
        _ = try await rig.coordinator().delete(.day(outboxDay1))

        // The failed send may still land, so the delete waits out the batch's landing window (round 3).
        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3)])
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1)])
        #expect(try await rig.store.operation(batch.id)?.state == .acknowledged)
    }
}

/// Lets a fault hook reach the rig it belongs to.
final class RigBox: @unchecked Sendable {
    // Written once before the first flush, then only read.
    var rig: OutboxRig?
}
