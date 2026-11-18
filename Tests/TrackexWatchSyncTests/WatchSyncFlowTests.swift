import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The fixtures' phone settings and heartbeat (watch-phone-context--after-seq1.json).
private let fixtureSettings = PhoneContextSettings(
    zones: [
        ZoneCircle(centre: Coordinate(latitude: 50.0, longitude: 10.2), radiusMetres: 150),
        ZoneCircle(centre: Coordinate(latitude: 50.003, longitude: 10.204), radiusMetres: 400)
    ],
    mode: .a, staleAfterSeconds: 180, configVersion: 7)
private let fixtureHeartbeat = Date(timeIntervalSince1970: 1_781_605_200)

private func makeReceiver(_ sink: ScriptedPointSink, _ published: PublishedContexts, now: Date = fixtureHeartbeat) -> WatchBatchReceiver {
    WatchBatchReceiver(sink: sink, settings: { fixtureSettings }, now: { now }, publish: { await published.append($0) })
}

/// Watch and phone joined by a link that can drop or repeat deliveries.
private struct Link {
    let persistence = MemoryPersistence()
    let sink = ScriptedPointSink()
    let published = PublishedContexts()
    var watch: WatchBatchQueue
    let phone: WatchBatchReceiver

    init() throws {
        watch = try WatchBatchQueue(persistence: persistence)
        phone = makeReceiver(sink, published)
    }

    /// The watch app relaunching after a restart: a new queue on the same storage.
    mutating func restartWatch() throws { watch = try WatchBatchQueue(persistence: persistence) }

    /// Sends a batch as WatchConnectivity would: encoded, then decoded on the phone.
    func deliver(_ batch: WatchBatch) async throws -> PointSinkReceipt {
        try await phone.receive(payload: WatchPayloadCodec.encode(batch))
    }

    /// The phone's latest context reaches the watch, which deletes acknowledged batches.
    func deliverLatestContext() async throws {
        guard let context = await published.last else { return }
        let received = try WatchPayloadCodec.decodePhoneContext(WatchPayloadCodec.encode(context))
        try await watch.acknowledge(received.ack)
    }

    /// Resends until every batch is acknowledged.
    func drain() async throws {
        var rounds = 0
        while try await !watch.batchesToSend(outstanding: []).isEmpty {
            for batch in await watch.batchesToSend(outstanding: []) { _ = try await deliver(batch) }
            try await deliverLatestContext()
            rounds += 1
            #expect(rounds < 10)
            if rounds >= 10 { return }
        }
    }
}

/// One fixture batch in arrival order and the context the phone must publish after it.
private struct FixtureStep {
    var batch: String
    var context: String
    var ackedSeq: Int
    var repeated = false
}

@Suite struct WatchSyncFlowTests {
    @Test func fixtureArrivalOrderPublishesTheFixtureContexts() async throws {
        let sink = ScriptedPointSink()
        let published = PublishedContexts()
        let phone = makeReceiver(sink, published)

        let first = try await phone.launch(installID: nil)
        #expect(try sameJSON(WatchPayloadCodec.encode(first), watchFixture("watch-phone-context--first-launch-no-ack")))

        let steps = [
            FixtureStep(batch: "watch-batch--out-of-order-1-of-2-seq2", context: "watch-phone-context--after-seq2-only", ackedSeq: 0),
            FixtureStep(batch: "watch-batch--out-of-order-2-of-2-seq1", context: "watch-phone-context--after-seq1", ackedSeq: 2),
            FixtureStep(
                batch: "watch-batch--repeated-1-of-2-seq3", context: "watch-phone-context--after-repeated-seq3", ackedSeq: 3),
            FixtureStep(
                batch: "watch-batch--repeated-2-of-2-seq3", context: "watch-phone-context--after-repeated-seq3",
                ackedSeq: 3, repeated: true)
        ]
        for step in steps {
            let receipt = try await phone.receive(payload: watchFixture(step.batch))
            #expect(receipt.ackedSeq == step.ackedSeq, "\(step.batch)")
            #expect(receipt.repeatedBatch == step.repeated, "\(step.batch)")
            #expect(receipt.stored == (step.repeated ? 0 : 3), "\(step.batch)")
            let context = try #require(await published.last)
            #expect(try sameJSON(WatchPayloadCodec.encode(context), watchFixture(step.context)), "\(step.context)")
        }
        #expect(await sink.points.count == 9)
        #expect(await sink.commits == 3)
    }

    @Test func batchTwoBeforeBatchOneIsStoredButNotAcknowledgedUntilOneCommits() async throws {
        let link = try Link()
        try await link.watch.append([watchPoint(0), watchPoint(20)])
        let one = try #require(try await link.watch.seal().first)
        try await link.watch.append([watchPoint(40)])
        let two = try #require(try await link.watch.seal().first)
        #expect((one.seq, two.seq) == (1, 2))

        #expect(try await link.deliver(two).ackedSeq == 0)
        #expect(await link.sink.points.count == 1)
        try await link.deliverLatestContext()
        #expect(await link.watch.unacknowledgedSeqs == [1, 2])

        #expect(try await link.deliver(one).ackedSeq == 2)
        try await link.deliverLatestContext()
        #expect(await link.watch.unacknowledgedSeqs == [])
        #expect(await link.sink.points == [watchPoint(0), watchPoint(20), watchPoint(40)])
    }

    @Test func duplicateDeliveryStoresEachPointOnce() async throws {
        let link = try Link()
        let points = (0..<5).map { watchPoint($0 * 10) }
        try await link.watch.append(points)
        let batch = try #require(try await link.watch.seal().first)
        let first = try await link.deliver(batch)
        let second = try await link.deliver(batch)
        #expect(first.stored == 5 && !first.repeatedBatch)
        #expect(second.stored == 0 && second.repeatedBatch && second.ackedSeq == 1)
        #expect(await link.sink.points == points)
        #expect(await link.published.all.map { $0.ack?.ackedSeq } == [1, 1])
        try await link.deliverLatestContext()
        #expect(await link.watch.unacknowledgedSeqs == [])
    }

    @Test func lostAcknowledgementIsRepairedByTheResend() async throws {
        let link = try Link()
        let points = (0..<3).map { watchPoint($0 * 10) }
        try await link.watch.append(points)
        let batch = try #require(try await link.watch.seal().first)
        _ = try await link.deliver(batch)
        // The context never reaches the watch; the transfer finished, so nothing is outstanding.
        #expect(await link.watch.batchesToSend(outstanding: [batch.seq]) == [])
        let resend = await link.watch.batchesToSend(outstanding: [])
        #expect(resend == [batch])
        let receipt = try await link.deliver(resend[0])
        #expect(receipt.repeatedBatch && receipt.ackedSeq == 1)
        try await link.deliverLatestContext()
        #expect(await link.watch.unacknowledgedSeqs == [])
        #expect(await link.sink.points == points)
    }

    @Test func watchRestartBetweenSendAndAcknowledgementLosesAndDuplicatesNothing() async throws {
        var link = try Link()
        let installID = await link.watch.installID
        try await link.watch.append([watchPoint(0), watchPoint(10)])
        let sent = try #require(try await link.watch.seal().first)
        try await link.watch.append([watchPoint(20)])

        try link.restartWatch()
        #expect(await link.watch.installID == installID)
        #expect(await link.watch.lastSeq == 1)
        #expect(await link.watch.unacknowledgedSeqs == [1])
        #expect(await link.watch.pendingPointCount == 1)
        #expect(await link.watch.unacknowledgedPointCount == 3)

        // The transfer queued before the restart arrives, and the ack reaches the restarted watch.
        _ = try await link.deliver(sent)
        try await link.deliverLatestContext()
        #expect(await link.watch.unacknowledgedSeqs == [])
        #expect(await link.watch.unacknowledgedPointCount == 1)

        let next = try #require(try await link.watch.seal().first)
        #expect(next.seq == 2)
        try await link.drain()
        #expect(await link.sink.points == [watchPoint(0), watchPoint(10), watchPoint(20)])
    }

    @Test func transferLostInTheRestartIsResentOnce() async throws {
        var link = try Link()
        try await link.watch.append([watchPoint(0)])
        try await link.watch.seal()
        try link.restartWatch()
        try await link.watch.append([watchPoint(10)])
        try await link.watch.seal()
        try await link.drain()
        #expect(await link.sink.points == [watchPoint(0), watchPoint(10)])
        #expect(await link.sink.commits == 2)
    }

    @Test func failedCommitPublishesNothingAndTheResendCommits() async throws {
        let link = try Link()
        try await link.watch.append([watchPoint(0)])
        let batch = try #require(try await link.watch.seal().first)
        await link.sink.failNextCommit()
        await #expect(throws: ScriptedFailure.self) { try await link.deliver(batch) }
        #expect(await link.published.all.isEmpty)
        #expect(await link.sink.points.isEmpty)
        try await link.drain()
        #expect(await link.sink.points == [watchPoint(0)])
    }

    @Test func contextCarriesHeartbeatZonesAndAcknowledgementTogether() async throws {
        let sink = ScriptedPointSink()
        let published = PublishedContexts()
        let now = Date(timeIntervalSince1970: 1_781_606_000)
        let phone = makeReceiver(sink, published, now: now)
        let installID = UUID()
        try await phone.receive(WatchBatch(installID: installID, seq: 1, points: [watchPoint(0)]))
        #expect(await published.all.count == 1)
        let context = try #require(await published.last)
        #expect(context.heartbeatAt == now)
        #expect(context.zones == fixtureSettings.zones)
        #expect(context.ack == WatchAck(installID: installID, ackedSeq: 1))
        let body = try JSONSerialization.jsonObject(with: WatchPayloadCodec.encode(context)) as? [String: Any]
        #expect(Set(body?.keys.map { $0 } ?? []) == ["schema", "heartbeat_at", "zones", "mode", "stale_after_s", "config_version", "ack"])
    }

    @Test func launchRepublishesTheStoredAcknowledgement() async throws {
        let sink = ScriptedPointSink()
        let installID = UUID()
        let before = makeReceiver(sink, PublishedContexts())
        for seq in [1, 2, 4] { try await before.receive(WatchBatch(installID: installID, seq: seq, points: [watchPoint(seq)])) }

        let published = PublishedContexts()
        let after = makeReceiver(sink, published)
        let context = try await after.launch(installID: installID)
        #expect(context.ack == WatchAck(installID: installID, ackedSeq: 2))
        #expect(await published.all == [context])
    }

    @Test func installIDAndSeqPersistInAFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-watchsync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = FileWatchSyncPersistence(url: directory.appendingPathComponent("sync.json"))
        let first = try WatchBatchQueue(persistence: persistence)
        let installID = await first.installID
        try await first.append((0..<1001).map { watchPoint($0) })
        let sealed = try await first.seal()
        #expect(sealed.map(\.seq) == [1, 2, 3])
        #expect(sealed.map(\.points.count) == [500, 500, 1])

        let second = try WatchBatchQueue(persistence: persistence)
        #expect(await second.installID == installID)
        #expect(await second.lastSeq == 3)
        #expect(await second.batchesToSend(outstanding: [2]).map(\.seq) == [1, 3])
        try await second.append([watchPoint(2000)])
        #expect(try await second.seal().map(\.seq) == [4])
        #expect(try await second.acknowledge(WatchAck(installID: UUID(), ackedSeq: 4)) == 0)
        #expect(try await second.acknowledge(WatchAck(installID: installID, ackedSeq: 3)) == 3)
        #expect(await second.unacknowledgedSeqs == [4])
    }

    @Test func failedSaveChangesNothing() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0)])
        persistence.setFailSaves(true)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        await #expect(throws: ScriptedFailure.self) { try await queue.append([watchPoint(10)]) }
        #expect(await queue.lastSeq == 0)
        #expect(await queue.pendingPointCount == 1)
        persistence.setFailSaves(false)
        #expect(try await queue.seal().map(\.seq) == [1])
        var phone = watchPoint(20)
        phone.source = .phone
        await #expect(throws: WatchBatchQueueError.notAWatchPoint) { try await queue.append([phone]) }
    }

    @Test func randomDropsRepeatsAndRestartsLoseAndDuplicateNoPoint() async throws {
        for seed in UInt64(1)...UInt64(20) {
            var rng = SplitMix(seed: seed)
            var link = try Link()
            var appended: [Point] = []
            var inFlight: [WatchBatch] = []
            for _ in 0..<120 { try await randomStep(&link, &rng, &appended, &inFlight) }
            try await link.watch.seal()
            try await link.drain()
            #expect(await link.sink.points == appended, "seed \(seed)")
            #expect(await link.sink.duplicatePoints == 0, "seed \(seed)")
            #expect(await link.watch.unacknowledgedSeqs.isEmpty, "seed \(seed)")
        }
    }
}

/// One random action: append, seal, deliver (out of order or again), pass the context, restart or resend.
private func randomStep(_ link: inout Link, _ rng: inout SplitMix, _ appended: inout [Point], _ inFlight: inout [WatchBatch]) async throws {
    switch rng.next() % 6 {
    case 0:
        let points = (0..<Int(rng.next() % 4 + 1)).map { watchPoint(appended.count + $0) }
        try await link.watch.append(points)
        appended += points
    case 1:
        inFlight += try await link.watch.seal()
    case 2:
        guard !inFlight.isEmpty else { return }
        let index = Int(rng.next() % UInt64(inFlight.count))
        _ = try await link.deliver(inFlight[index])
        if rng.next() % 3 != 0 { inFlight.remove(at: index) }
    case 3:
        if rng.next() % 2 == 0 { try await link.deliverLatestContext() }
    case 4:
        // A restart drops the transfers WatchConnectivity had queued.
        if rng.next() % 4 == 0 {
            try link.restartWatch()
            inFlight.removeAll()
        }
    default:
        inFlight += await link.watch.batchesToSend(outstanding: Set(inFlight.map(\.seq)))
    }
}

/// Deterministic generator so every run explores the same interleavings.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
