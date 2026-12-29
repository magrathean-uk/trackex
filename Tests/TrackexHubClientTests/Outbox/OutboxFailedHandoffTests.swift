import Foundation
import SQLite3
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A send that failed hands nothing off: a zone saved before the retry keeps its covered fix from the hub (round 3
/// blocker 2, pre-review).
@Suite("Outbox: a failed send and a zone saved before the retry")
struct OutboxFailedHandoffTests {
    @Test func theRetryOfAFailedSendLeavesOutAFixAZoneNowCovers() async throws {
        let rig = try OutboxRig()
        let points = outboxTrack(from: 0, count: 2, startMetres: 0) + outboxTrack(from: 600, count: 1, startMetres: 2000)
        try await rig.commit(points)
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        #expect(await rig.hub.stored.isEmpty)

        let zone = ZoneCircle(centre: Coordinate(latitude: outboxNorth(0), longitude: -30), radiusMetres: 100)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        await rig.outbox.flush(trigger: .relaunch)
        let sent = await rig.hub.stored.values
        #expect(sent.count == 1)
        #expect(sent.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
    }
}

/// One expiry for the first background grant; later grants have all their time.
private final class FirstGrantExpiry: Sendable {
    let first = BackgroundTimeExpiry()
    private let used = Mutex(false)

    var grant: OutboxBackgroundTime {
        { [self] body in
            let isFirst = used.withLock { used -> Bool in
                defer { used = true }
                return !used
            }
            try await BackgroundTimeExpiry.$current.withValue(isFirst ? first : nil) { try await body() }
        }
    }
}

private struct SettlingFailed: Error {}

private extension StoreOutbox {
    func plantFailedSettlement(after delay: Duration) {
        handoffSettlement = Task {
            try? await Task.sleep(for: delay)
            throw SettlingFailed()
        }
    }
}

/// A handover that fails once the background time has run out leaves no task and no timer unless one is scheduled.
@Suite("Outbox: retries after a failed handover", .serialized, .stopsUploadRigs)
struct OutboxFailedHandoverRetryTests {
    @Test func aPrivacyGapAfterExpiryRetriesWithThePointGapAndOrderKept() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { _ in .json(200, okReply) }
        let rig = try UploadRig(stub, pin: certificate.pin)
        let expiry = FirstGrantExpiry()
        let sleeper = DeadlineSleeper()
        let outbox = StoreOutbox(
            store: rig.store, hub: rig.hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: rig.clock.function, sleep: sleeper.sleep, fault: nil, uploader: rig.uploader,
            runWithBackgroundTime: expiry.grant)
        UploadRigRegistry.stopAtTeardown(outbox)
        var hidden = outboxTrack(from: 10, count: 1, startMetres: 150)[0]
        hidden.source = .watch
        var successor = outboxTrack(from: 30, count: 1, startMetres: 300)[0]
        successor.source = .watch
        let area = try await rig.store.deleteLocally(.area(ZoneCircle(centre: hidden.coordinate, radiusMetres: 20)))
        try await rig.store.markInFlight(area.id.rawValue)
        try await rig.store.acknowledgeDelete(area.id.rawValue, hubDeleted: 0)
        _ = try await rig.store.pointSink.commit([hidden, successor], origin: .watch(
            WatchBatchKey(installID: UUID(), seq: 1)), endOfStream: true)
        await rig.hub.script(.waitForCancellation)

        let flush = Task { await outbox.flush() }
        try await eventually("the in-process send started") { await rig.hub.ingestCalls == 1 }
        _ = try await rig.store.deleteLocally(.day(outboxDay2))
        expiry.first.expire()
        await flush.value

        #expect(stub.requests.isEmpty, "the gap cannot go through the background session")
        #expect(try await rig.store.pendingPoints().count == 1)
        #expect(await outbox.nextRetry == rig.clock.now.addingTimeInterval(5))
        try await eventually("one retry") { sleeper.requested == [5] }

        rig.clock.advance(PhoneStore.landingWindow)
        sleeper.fire()
        try await eventually("sent, then deleted") { await rig.hub.calls.count == 3 }
        #expect(await rig.hub.calls == [.ingest(1), .ingest(1), .deleteDay(outboxDay2)])
        let gaps = await rig.hub.submittedWatchPrivacyGaps
        #expect(gaps.count == 2 && gaps.first == gaps.last && gaps.first?.isEmpty == false)
        await outbox.stop()
    }

    @Test func aStopDuringASendSchedulesNoRetry() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.hub.script(.waitForCancellation)
        let outbox = rig.outbox
        let flush = Task { await outbox.flush() }
        try await eventually("the send started") { await rig.hub.ingestCalls == 1 }
        await rig.outbox.stop()
        await flush.value
        #expect(await rig.outbox.nextRetry == nil)
        #expect(rig.retries.requested.isEmpty)
    }

    @Test func aFlushAndACompletionThatMeetOnOneFailureBackOffOnce() async throws {
        let rig = try OutboxRig()
        try await rig.commit(outboxTrack(from: 0, count: 1))
        let batch = try #require(try await rig.store.formBatch()).id
        try await rig.store.markInFlight(batch)
        await rig.outbox.plantFailedSettlement(after: .milliseconds(500))
        let outbox = rig.outbox
        let flush = Task { await outbox.flush() }
        // The flush waits on the settling first, so it gets the failure.
        try await Task.sleep(for: .milliseconds(100))
        await outbox.finishBackgroundUpload(batch, .failed)
        await flush.value
        #expect(await outbox.failures == 1)
        #expect(await outbox.nextRetry == rig.clock.now.addingTimeInterval(5))
    }
}

/// A second connection to the store's file, which makes the refusal count unwritable.
private func execute(_ sql: String, at path: String) throws {
    var database: OpaquePointer?
    try #require(sqlite3_open(path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    sqlite3_busy_timeout(database, 5000)
    try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
}

@Suite("Outbox: a refusal without pin proof that cannot be counted yet", .serialized)
struct OutboxOwedRefusalTests {
    @Test(arguments: [1, 3])
    func nothingIsSentUntilItIsCounted(_ refusals: Int) async throws {
        let database = try OutboxDatabase()
        let rig = try OutboxRig(store: database.open())
        try await rig.commit(outboxTrack(from: 0, count: 1))
        let batch = try #require(try await rig.store.formBatch()).id
        try await rig.store.markInFlight(batch)
        try execute("""
            CREATE TRIGGER refuse_count BEFORE UPDATE OF unverified_count ON outbox_operation
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """, at: database.path)

        for _ in 0..<refusals { await rig.outbox.finishBackgroundUpload(batch, .unverifiedRefusal) }
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.ingestCalls == 0)
        #expect(await rig.outbox.owedRefusals[batch] == refusals)

        try execute("DROP TRIGGER refuse_count", at: database.path)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.outbox.owedRefusals.isEmpty)
        if refusals < StoreOutbox.maxUnverifiedRefusals {
            #expect(await rig.hub.ingestCalls == 1, "counted, then sent")
        } else {
            #expect(await rig.hub.ingestCalls == 0)
            #expect(try await rig.outbox.status().quarantineReasons == [StoreOutbox.unverifiedRefusalCode])
        }
    }
}
