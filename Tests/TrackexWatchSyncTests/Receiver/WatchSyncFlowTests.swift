import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// DEC-056 end to end: the phone store is reset (app deleted and reinstalled) while the watch has had batches
/// 1 to 3 acknowledged and deleted and still holds 4 to 6. The watch's floor closes the gap.
@Suite struct WatchSyncFlowTests {
    /// Batches 1 to 3 committed and acknowledged on the watch; 4 to 6 sealed but not delivered; then the phone reset.
    private func resetWithFloorThree() async throws -> (ReceiverHarness, [WatchBatch]) {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        for index in 0..<3 { try await h.transfer(h.seal(watchTrack(index * 10..<index * 10 + 5))) }
        try await h.deliverLatestContext()
        #expect(await h.watch.floor == 3)
        var held: [WatchBatch] = []
        for index in 3..<6 { held.append(try await h.seal(watchTrack(index * 10..<index * 10 + 5))) }
        #expect(await h.watch.unacknowledgedSeqs == [4, 5, 6])

        try h.resetPhone()
        #expect(try await h.launchPhone().ack == nil)
        try await h.deliverLatestContext()
        #expect(await h.watch.floor == 3)
        return (h, held)
    }

    private func watchContext(_ h: ReceiverHarness) async throws -> Data {
        try WatchPayloadCodec.encode(await h.watch.context(state: .full))
    }

    /// A point by its time and place (the store keeps coordinates to the microdegree).
    private static func identity(_ point: Point) -> String {
        "\(point.timestamp.timeIntervalSince1970) \(String(format: "%.6f %.6f", point.latitude, point.longitude))"
    }

    @Test func batchesHeldAfterAResetAreCommittedWhenTheFloorArrives() async throws {
        let (h, held) = try await resetWithFloorThree()
        let install = await h.watch.installID
        for batch in [held[1], held[2], held[0]] { #expect(try await h.transfer(batch).ackedSeq == 0) }
        #expect(try await h.pending().isEmpty, "4 to 6 wait above a gap that will never close")

        await h.phone.receiver.receive(watchContext: try watchContext(h))
        #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 6))
        #expect(try await h.phone.sink.ackedSeq(installID: install) == 6)
        // Exactly the points of the three held batches, none substituted or repeated.
        let expected = held.flatMap(\.points)
        let committed = try await h.pending()
        #expect(committed.count == 15)
        #expect(committed.map(Self.identity).sorted() == expected.map(Self.identity).sorted())
        #expect(h.installs.load() == install)

        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        #expect(await h.watch.floor == 6)
        // Nothing is held any more: a resend of any of them is a repeat.
        for batch in held { #expect(try await h.transfer(batch).repeatedBatch) }
        #expect(try await h.pending() == committed, "the retransmissions changed nothing")
    }

    @Test func aFloorThatArrivesBeforeItsBatchesLetsThemFollowOn() async throws {
        let (h, held) = try await resetWithFloorThree()
        let install = await h.watch.installID
        await h.phone.receiver.receive(watchContext: try watchContext(h))
        #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 3))
        let sentBefore = h.link.sent.count
        // The same floor again moves nothing and publishes nothing.
        await h.phone.receiver.receive(watchContext: try watchContext(h))
        #expect(h.link.sent.count == sentBefore)
        for batch in held { try await h.transfer(batch) }
        #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 6))
        #expect(try await h.pending().count == 15)
    }

    @Test func aSchemaOneContextOrAFloorOfZeroChangesNothing() async throws {
        let (h, _) = try await resetWithFloorThree()
        let install = await h.watch.installID
        let sentBefore = h.link.sent.count
        let legacy = WatchContext(installID: install, state: .full, lastSeq: 6)
        await h.phone.receiver.receive(watchContext: try WatchPayloadCodec.encode(legacy))
        let zero = WatchContext(installID: install, state: .full, lastSeq: 0, ackedSeq: 0)
        await h.phone.receiver.receive(watchContext: try WatchPayloadCodec.encode(zero))
        #expect(h.link.sent.count == sentBefore)
        #expect(try await h.phone.sink.ackedSeq(installID: install) == 0)
    }

    /// The stored context is applied at launch, after the launch context and before newer deliveries.
    @Test func theStoredWatchContextIsAppliedAtLaunch() async throws {
        let (h, held) = try await resetWithFloorThree()
        let install = await h.watch.installID
        try h.relaunchPhone()
        let stored = ReceivedWatchContext(await h.watch.context(state: .full), receivedAt: Date(), reportedAt: nil)
        #expect(stored.ackedSeq == 3)
        let sentBefore = h.link.sent.count
        h.phone.receiver.deliverStored(stored)
        h.phone.receiver.deliver(.batch(try WatchPayloadCodec.encode(held[0])))
        h.phone.receiver.finishInbox()
        await h.phone.receiver.run(zones: [])
        let acks = h.link.sent.dropFirst(sentBefore).map(\.ack)
        #expect(acks == [nil, WatchAck(installID: install, ackedSeq: 3), WatchAck(installID: install, ackedSeq: 4)])
    }

    /// A replayed context (the saved copy, or WatchConnectivity's received application context at activation) of
    /// another install raises only that install's floor: it never replaces the current install or publishes its ack.
    @Test func aReplayedContextOfAnotherInstallNeitherReplacesTheCurrentOneNorPublishesItsAck() async throws {
        let (h, _) = try await resetWithFloorThree()
        let installA = await h.watch.installID
        let stored = ReceivedWatchContext(await h.watch.context(state: .full), receivedAt: Date(), reportedAt: nil)
        // Install B (the watch app reinstalled) commits its first batch before sending a context of its own.
        let installB = UUID()
        try await h.transfer(WatchBatch(installID: installB, seq: 1, points: watchTrack(100..<105)))
        #expect(h.installs.load() == installB)

        try h.relaunchPhone()
        let sentBefore = h.link.sent.count
        h.phone.receiver.deliverStored(stored)
        h.phone.receiver.deliver(.storedWatchContext(try WatchPayloadCodec.encode(stored.context)))
        h.phone.receiver.finishInbox()
        await h.phone.receiver.run(zones: [])
        let acks = h.link.sent.dropFirst(sentBefore).map(\.ack)
        #expect(acks == [WatchAck(installID: installB, ackedSeq: 1)], "only the launch context, with B's ack")
        #expect(h.installs.load() == installB)
        #expect(try await h.phone.sink.ackedSeq(installID: installA) == 3, "A's own floor is still applied")
    }

    /// The replay of the current install's own context applies and publishes as a live one does.
    @Test func aReplayedContextOfTheCurrentInstallPublishesItsFloor() async throws {
        let (h, _) = try await resetWithFloorThree()
        let install = await h.watch.installID
        h.installs.save(install)
        let sentBefore = h.link.sent.count
        await h.phone.receiver.receive(watchContext: try watchContext(h), replay: true)
        #expect(h.link.sent.dropFirst(sentBefore).map(\.ack) == [WatchAck(installID: install, ackedSeq: 3)])
    }

    /// Review blocker: the phone committed and acknowledged batch 3, then lost its store; the watch deleted 3 but a
    /// retransmission is still in flight. Floor 3 arriving first must not make the phone drop that only copy.
    @Test func aRetransmissionThatArrivesAfterItsFloorIsStillCommitted() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        var batches: [WatchBatch] = []
        for index in 0..<3 { batches.append(try await h.seal(watchTrack(index * 10..<index * 10 + 5))) }
        for batch in batches { try await h.transfer(batch) }
        try await h.deliverLatestContext()
        #expect(await h.watch.floor == 3)

        try h.resetPhone()
        try await h.launchPhone()
        await h.phone.receiver.receive(watchContext: try watchContext(h))
        let late = try await h.transfer(batches[2])
        #expect(!late.repeatedBatch)
        #expect(try await h.pending().count == 5)
        #expect(try await h.transfer(batches[2]).repeatedBatch)
        #expect(try await h.pending().count == 5)
    }

    /// A value saved by an older build has no `ackedSeq` and still loads, with no floor.
    @Test func aStoredContextFromAnOlderBuildLoadsWithoutAFloor() throws {
        let old = #"{"installID":"3F2A6C1E-8D4B-4F7A-9C2E-5B1D0A7E6F43","state":"full","lastSeq":6,"receivedAt":0}"#
        let decoded = try JSONDecoder().decode(ReceivedWatchContext.self, from: Data(old.utf8))
        #expect(decoded.ackedSeq == nil)
        #expect(decoded.context.ackedSeq == nil)
        #expect(decoded.lastSeq == 6)
    }

    /// A phone that never moves its ack (build 10 ignores the floor): repeated contexts every 10 s trigger at most
    /// one resend per batch and one context republish per 60 s.
    @Test func repeatedContextsFromAPhoneThatIgnoresTheFloorAreThrottled() async throws {
        let (h, _) = try await resetWithFloorThree()
        var throttle = WatchSyncThrottle()
        let start = Date(timeIntervalSince1970: 1_781_605_200)
        var resends: [Int: Int] = [:]
        var republished = 0
        let initial = await h.watch.context(state: .full)
        throttle.notePublished(initial, now: start)
        for tick in 0..<19 {
            let now = start.addingTimeInterval(Double(tick) * 10)
            let ack = try #require(h.link.last).ack
            let deleted = try await h.watch.acknowledge(ack)
            let batches = throttle.resendable(await h.watch.batchesToSend(outstanding: []), ackDeleted: deleted > 0, now: now)
            for batch in batches { resends[batch.seq, default: 0] += 1 }
            throttle.noteSent(batches.map(\.seq), unacknowledged: await h.watch.unacknowledgedSeqs, now: now)
            let context = await h.watch.context(state: .full)
            if throttle.shouldPublish(context, phoneAck: ack, now: now) {
                republished += 1
                throttle.notePublished(context, now: now)
            }
        }
        // 180 s of contexts: sends at 0, 60, 120 and 180 s.
        #expect(resends == [4: 4, 5: 4, 6: 4])
        #expect(republished == 3)
    }
}
