import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// The phone receiver end to end, from a sealed watch batch through `PointSink` into the GRDB store and
/// its outbox. Each batch releases its final point before acknowledgement.
@Suite struct PhoneReceiverTests {
    // MARK: M01-T03 cases

    @Test func batchTwoBeforeBatchOneIsHeldUnacknowledgedThenBothCommit() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        let one = try await h.seal(watchTrack(0..<10))
        let two = try await h.seal(watchTrack(10..<20))
        let install = await h.watch.installID

        let early = try await h.transfer(two)
        #expect(early == PointSinkReceipt(ackedSeq: 0))
        #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 0))
        #expect(try await h.pending().isEmpty)

        let closing = try await h.transfer(one)
        #expect(closing.ackedSeq == 2)
        #expect(closing.stored == 20)
        #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 2))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        #expect(try await h.outboxPoints() == h.expected(watchTrack(0..<20)))
    }

    @Test func duplicateDeliveryAddsNothingAndRepublishesTheAck() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        let one = try await h.seal(watchTrack(0..<10))
        try await h.transfer(one)
        let contexts = h.link.sent.count
        let again = try await h.transfer(one)
        #expect(again.repeatedBatch)
        #expect(again.stored == 0)
        #expect(h.link.sent.count == contexts + 1)
        #expect(h.link.last?.ack?.ackedSeq == 1)
        #expect(try await h.pending() == h.expected(watchTrack(0..<10)))
    }

    @Test func aLostAcknowledgementIsRepairedByTheResend() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(h.seal(watchTrack(0..<10)))
        // The context never reaches the watch; it resends.
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        #expect(try await h.pending() == h.expected(watchTrack(0..<10)))
    }

    @Test func aWatchRestartBetweenSendAndAckLosesAndDuplicatesNothing() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(h.seal(watchTrack(0..<10)))
        try h.restartWatch()
        try await h.watch.append(watchTrack(10..<20))
        try await h.watch.seal()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        #expect(try await h.outboxPoints() == h.expected(watchTrack(0..<20)))
    }

    @Test func aPreviouslyHeldPointIsReleasedByTheNextBatch() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        let first = try await h.seal(watchTrack(0..<3))
        let old = try await h.phone.store.pointSink.commit(first.points, origin: .watch(first.key), endOfStream: false)
        #expect(old.stored == 2)
        let second = try await h.seal(watchTrack(3..<6))
        let receipt = try await h.transfer(second)
        #expect(receipt.stored == 4)
        #expect(try await h.pending() == h.expected(watchTrack(0..<6)))
    }

    // MARK: Deleted day

    @Test func aBatchForADeletedDayIsAcknowledgedAndStoresNothingOfThatDay() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        let one = try await h.seal(watchTrack(0..<10))
        let late = try await h.seal(watchTrack(10..<20))
        try await h.transfer(one)
        let deleted = watchPoint(0).day
        _ = try await h.phone.store.deleteLocally(.day(deleted))

        let receipt = try await h.transfer(late)
        // Every point in the second batch is dropped by the tombstone.
        #expect(receipt.droppedByTombstone == 10)
        #expect(receipt.ackedSeq == 2)
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)

        // The next day's points are kept.
        let nextDay = (0..<5).map { watchPoint(86_400 + $0) }
        #expect(nextDay[0].day != deleted)
        try await h.transfer(h.seal(nextDay))
        let pending = try await h.pending()
        #expect(pending.allSatisfy { $0.day != deleted })
        #expect(pending == (await h.expected(nextDay)))
    }

    // MARK: Crashes

    enum Crash: CaseIterable, Sendable {
        case beforeCommit, afterCommitBeforePublish, afterPublish
    }

    @Test(arguments: Crash.allCases)
    func afterACrashTheRelaunchAndResendStoreEveryPointOnce(crash: Crash) async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(h.seal(watchTrack(0..<10)))
        try await h.deliverLatestContext()
        let two = try await h.seal(watchTrack(10..<20))
        let install = await h.watch.installID
        let contextsBefore = h.link.sent.count

        switch crash {
        case .beforeCommit:
            h.phone.sink.crashBeforeNextCommit()
            await #expect(throws: ScriptedFailure.self) { try await h.transfer(two) }
            #expect(h.link.sent.count == contextsBefore)
            #expect(await h.watch.unacknowledgedSeqs == [2])
            #expect(try await h.pending() == h.expected(watchTrack(0..<10)))
        case .afterCommitBeforePublish:
            h.link.failNextSend()
            await #expect(throws: ScriptedFailure.self) { try await h.transfer(two) }
            #expect(h.link.sent.count == contextsBefore)
            #expect(try await h.pending() == h.expected(watchTrack(0..<20)))
        case .afterPublish:
            try await h.transfer(two)
            #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 2))
            // The process dies before the context reaches the watch.
        }

        try h.relaunchPhone()
        let launch = try await h.launchPhone()
        #expect(launch.ack == WatchAck(installID: install, ackedSeq: crash == .beforeCommit ? 1 : 2))
        // The watch has not seen the launch context yet and resends batch 2.
        #expect(await h.watch.unacknowledgedSeqs == [2])
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        #expect(h.link.last?.ack == WatchAck(installID: install, ackedSeq: 2))
        #expect(try await h.outboxPoints() == h.expected(watchTrack(0..<20)))

        // A subsequent batch also stores its final point.
        try await h.transfer(h.seal(watchTrack(20..<21)))
        #expect(try await h.outboxPoints() == h.expected([watchPoint(20)]))
    }

    // MARK: Ordering and launch

    @Test func theContextIsPublishedOnlyAfterTheCommit() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(h.seal(watchTrack(0..<10)))
        try await h.transfer(h.seal(watchTrack(10..<20)))
        #expect(h.link.sent.map { $0.ack?.ackedSeq } == [nil, 1, 2])
        #expect(h.link.pendingAtSend == [0, 10, 20])
    }

    /// iOS launches the app in the background to hand over a queued transfer: the delivery arrives
    /// before the receiver runs, is kept, and is handled after the launch context with the stored ack.
    @Test func aTransferThatLaunchedTheAppIsCommittedAfterTheLaunchRepublish() async throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: 51, longitude: 11), radiusMetres: 100)
        let h = try await ReceiverHarness(zones: [zone])
        try await h.launchPhone()
        try await h.transfer(h.seal(watchTrack(0..<10)))
        let install = await h.watch.installID
        let two = try await h.seal(watchTrack(10..<20))

        try h.relaunchPhone()
        let before = h.link.sent.count
        let receiver = h.phone.receiver
        receiver.deliver(.batch(try WatchPayloadCodec.encode(two)))
        let watchContext = await h.watch.context(state: .full)
        receiver.deliver(.watchContext(try WatchPayloadCodec.encode(watchContext)))
        receiver.finishInbox()
        await receiver.run(zones: try await h.storedZones())

        let sent = Array(h.link.sent[before...])
        #expect(sent.map(\.ack) == [WatchAck(installID: install, ackedSeq: 1), WatchAck(installID: install, ackedSeq: 2)])
        #expect(sent.allSatisfy { $0.zones == [zone] })
        #expect(try await h.pending() == h.expected(watchTrack(0..<20)))
    }

    @Test func aBatchThatFailsToDecodeIsRecordedAndTheNextOneIsHandled() async throws {
        let h = try await ReceiverHarness()
        let log = RecordingLog()
        let store = try PhoneStore(path: h.databasePath)
        let link = h.link
        let publisher = PhoneContextPublisher { try link.send($0, pending: 0) }
        let receiver = PhoneWatchReceiver(sink: store.pointSink, publisher: publisher, installs: h.installs, diagnostics: log)
        let batch = try await h.seal(watchTrack(0..<3))
        receiver.deliver(.batch(Data("{}".utf8)))
        receiver.deliver(.batch(try WatchPayloadCodec.encode(batch)))
        receiver.finishInbox()
        await receiver.run(zones: [])
        #expect(try await store.pendingPoints() == h.expected(watchTrack(0..<3)))
        let transfers = log.events.filter { $0.kind == .transfer }
        #expect(transfers.map { $0.fields["committed"] } == [.bool(false), .bool(true)])
    }

    // MARK: Pilot evidence and presence

    @Test func theReceivedLineCarriesThePointTimesAndTheAppState() async throws {
        let h = try await ReceiverHarness()
        let log = RecordingLog()
        let store = try PhoneStore(path: h.databasePath)
        let link = h.link
        let publisher = PhoneContextPublisher { try link.send($0, pending: 0) }
        let receiver = PhoneWatchReceiver(sink: store.pointSink, publisher: publisher, installs: h.installs, diagnostics: log)
        receiver.setAppStateProvider { "not_running" }
        let batch = try await h.seal(watchTrack(0..<3))
        receiver.deliver(.batch(try WatchPayloadCodec.encode(batch)))
        receiver.finishInbox()
        await receiver.run(zones: [])
        let received = try #require(log.events.first { $0.kind == .transfer })
        #expect(received.fields["app_state"] == .string("not_running"))
        #expect(received.fields["timestamps"] == .string("1781604000000,1781604001000,1781604002000"))
    }

    /// A presence ping publishes the whole context with a fresh heartbeat and leaves one line.
    @Test func aPresencePingPublishesAFreshContext() async throws {
        let h = try await ReceiverHarness()
        let log = RecordingLog()
        let launchedAt = Date(timeIntervalSince1970: 1_781_604_000)
        let answeredAt = launchedAt.addingTimeInterval(12)
        let clock = ReceiverClock(launchedAt)
        let link = h.link
        // Time passes once the launch context is out, so the ping cannot reuse the launch heartbeat.
        let publisher = PhoneContextPublisher(now: { clock.now }, send: {
            try link.send($0, pending: 0)
            clock.set(answeredAt)
        })
        let receiver = PhoneWatchReceiver(
            sink: h.phone.sink, publisher: publisher, installs: h.installs, diagnostics: log, now: { clock.now })
        let ping = PresencePing(sentAt: launchedAt.addingTimeInterval(10))
        receiver.deliver(.presencePing(ping))
        receiver.finishInbox()
        await receiver.run(zones: [])
        #expect(h.link.sent.map(\.heartbeatAt) == [launchedAt, answeredAt])
        let lines = log.events.filter { $0.fields["direction"] == .string("presence_ping") }
        #expect(lines.count == 1)
        #expect(lines.first?.fields["age_s"] == .double(2))
    }

    @Test func thePresencePingRoundTripsAndIsNeverABatch() throws {
        let ping = PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010.5))
        #expect(PresencePing(userInfo: ping.userInfo) == ping)
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.body(of: ping.userInfo) }
        #expect(PresencePing(userInfo: WatchPayloadCodec.envelope(Data("{}".utf8))) == nil)
        #expect(PresencePing(userInfo: ["pilot_log_request": UUID().uuidString]) == nil)
    }

    @Test func theLastWatchContextIsKeptAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "watch-context-tests-\(UUID().uuidString)"))
        let at = Date(timeIntervalSince1970: 1_781_604_000)
        let context = ReceivedWatchContext(
            WatchContext(installID: UUID(), state: .dormant, lastSeq: 4), receivedAt: at, reportedAt: at)
        #expect(ReceivedWatchContextStore(defaults: defaults).load() == nil)
        ReceivedWatchContextStore(defaults: defaults).save(context)
        #expect(ReceivedWatchContextStore(defaults: defaults).load() == context)
    }

    // MARK: Out of order through a zone

    /// Batches that arrive out of order reach `ZoneFilter` in sequence order, so the stored stream keeps the
    /// in-order one's outside fixes and its one break. A held batch loses its interior fixes before it is held
    /// (round 2 review), so a crossing inside it has no rim points.
    @Test(arguments: [[3, 1, 2], [2, 3, 1], [3, 2, 1]])
    func outOfOrderBatchesThroughAZoneStoreTheInOrderStream(order: [Int]) async throws {
        // About 11 m between points. Centred on point 15 with a 92 m radius: points 7 to 23 lie inside, and 6 and 24
        // are about 8 m outside, clear of the zone by more than their 6 m accuracy, so both rims are genuine.
        func spaced(_ second: Int) -> Point {
            var point = watchPoint(second)
            point.latitude = 50 + Double(second) * 0.0001
            return point
        }
        let zone = ZoneCircle(centre: spaced(15).coordinate, radiusMetres: 92)

        func run(_ order: [Int]) async throws -> [Point] {
            let h = try await ReceiverHarness(zones: [zone])
            try await h.launchPhone()
            var batches: [WatchBatch] = []
            for range in [0..<10, 10..<20, 20..<30] { batches.append(try await h.seal(range.map(spaced))) }
            for seq in order { try await h.transfer(batches[seq - 1]) }
            try await h.deliverLatestContext()
            #expect(await h.watch.unacknowledgedSeqs.isEmpty)
            let pending = try await h.pending()
            let install = await h.watch.installID.uuidString
            #expect(pending.allSatisfy { $0.uploadDeviceID == install })
            return pending
        }

        let inOrder = try await run([1, 2, 3])
        #expect(inOrder.filter(\.synthetic).count == 2)
        #expect(inOrder.filter(\.breakBefore).count == 1)
        #expect(inOrder.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(inOrder.filter { !$0.synthetic }.allSatisfy { !ZoneSet(circles: [zone]).withholds($0) })
        #expect(inOrder.filter { !$0.synthetic }.count == 13, "points 0 to 6 and 24 to 29")
        func fixes(_ points: [Point]) -> [Point] {
            points.filter { !$0.synthetic }.map { var p = $0; p.breakBefore = false; p.keep = false; p.uploadDeviceID = nil; return p }
        }
        let arrived = try await run(order)
        #expect(fixes(arrived) == fixes(inOrder))
        #expect(arrived.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(arrived.filter { !$0.synthetic }.allSatisfy { !ZoneSet(circles: [zone]).withholds($0) })
        #expect(arrived.filter(\.breakBefore).count == 1)
    }
}

final class ReceiverClock: Sendable {
    private let value: Mutex<Date>
    init(_ start: Date) { value = Mutex(start) }
    var now: Date { value.withLock { $0 } }
    func set(_ date: Date) { value.withLock { $0 = date } }
}

final class RecordingLog: DiagnosticsLog {
    private let all = Mutex<[DiagnosticsEvent]>([])
    var events: [DiagnosticsEvent] { all.withLock { $0 } }
    func record(_ event: DiagnosticsEvent) { all.withLock { $0.append(event) } }
}

/// The phone's record of when it last heard from the watch (item 1B).
extension PhoneReceiverTests {
    /// Anything from the watch (a batch, a ping, a message) moves the inbound time without changing the last
    /// report; a burst within the resolution is one write, and a new context keeps a later inbound time.
    @Test func wordFromTheWatchIsRecordedWithoutMovingTheLastReport() throws {
        let defaults = try #require(UserDefaults(suiteName: "watch-context-tests-\(UUID().uuidString)"))
        let store = ReceivedWatchContextStore(defaults: defaults)
        let reported = Date(timeIntervalSince1970: 1_781_604_000)
        // Before any context there is nothing to attach the time to.
        store.noteInbound(at: reported)
        #expect(store.load() == nil)
        store.save(ReceivedWatchContext(
            WatchContext(installID: UUID(), state: .dormant, lastSeq: 4), receivedAt: reported, reportedAt: reported))
        #expect(store.load()?.lastWatchInboundAt == reported)
        store.noteInbound(at: reported.addingTimeInterval(30))
        #expect(store.load()?.lastWatchInboundAt == reported)
        let heard = reported.addingTimeInterval(9 * 3_600)
        store.noteInbound(at: heard)
        #expect(store.load()?.receivedAt == reported && store.load()?.lastWatchInboundAt == heard)
        // An older inbound never moves the time back.
        store.noteInbound(at: reported.addingTimeInterval(3_600))
        #expect(store.load()?.lastWatchInboundAt == heard)
        // A context delivered late (stamped before the last inbound) keeps the later inbound time.
        let late = ReceivedWatchContext(
            installID: UUID(), state: .full, lastSeq: 5, receivedAt: heard.addingTimeInterval(-60))
        store.save(late)
        #expect(store.load()?.state == .full && store.load()?.lastWatchInboundAt == heard)
    }

    /// A context saved by build 13 (no inbound time) still decodes.
    @Test func aContextSavedByAnOlderBuildStillDecodes() throws {
        let defaults = try #require(UserDefaults(suiteName: "watch-context-tests-\(UUID().uuidString)"))
        let id = UUID()
        let old = #"{"installID":"\#(id.uuidString)","state":"dormant","lastSeq":4,"receivedAt":800000000}"#
        defaults.set(Data(old.utf8), forKey: ReceivedWatchContextStore.key)
        let loaded = try #require(ReceivedWatchContextStore(defaults: defaults).load())
        #expect(loaded.installID == id && loaded.lastSeq == 4 && loaded.lastWatchInboundAt == nil)
    }
}
