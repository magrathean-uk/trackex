import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// The scripted hub, with a status check or receipt read that can fail before or instead of a submission.
private actor DiscoveryHub: HubAPI {
    enum Call: CaseIterable, Sendable { case protocolChoice, status, receipt }

    nonisolated let base = ScriptedHub()
    private var failing: (Call, HubError)?
    private(set) var failed = 0

    func fail(_ call: Call, with error: HubError) { failing = (call, error) }
    func heal() { failing = nil }

    private func check(_ call: Call) throws {
        guard let failing, failing.0 == call else { return }
        failed += 1
        throw failing.1
    }

    func inputUploadsUseManagedRecovery() async throws -> Bool {
        try check(.protocolChoice)
        return await base.managedHistoryKnown()
    }

    func historyStatus() async throws -> HubHistoryStatus {
        try check(.status)
        return try await base.historyStatus()
    }

    func inputReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubInputReceipt? {
        try check(.receipt)
        return try await base.inputReceipt(operationID, at: expected)
    }

    func managedHistoryKnown() async -> Bool { await base.managedHistoryKnown() }
    func inputAcceptance() async -> HubInputAcceptance? { await base.inputAcceptance() }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws {
        try await base.ingest(points, identity: identity)
    }
    func ingest(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap]) async throws {
        try await base.ingest(points, identity: identity, watchPrivacyGaps: watchPrivacyGaps)
    }

    // Not reached by these uploads.
    func deletionReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubDeletionReceipt? { nil }
    func pairingState() async -> PairingState { .unpaired }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> { throw HubError.notPaired }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        throw HubError.notPaired
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> { throw HubError.notPaired }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteDay(_ date: LocalDay, before: Date?) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle, before: Date?) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

private let discoveryFailures: [HubError] = [
    .rejected(status: 403, code: "forbidden", message: ""),
    .rejected(status: 405, code: "method_not_allowed", message: ""),
    .rejected(status: 404, code: "not_found", message: ""),
    .rejected(status: 404, code: "unknown", message: ""),
    .rejected(status: 408, code: "busy", message: ""),
    .rejected(status: 425, code: "busy", message: ""),
    .rejected(status: 429, code: "busy", message: ""),
    .server(status: 503, code: nil)
]

/// A refused status check or receipt read says nothing about the points: it backs off, and only a refusal of the
/// submitted batch splits or holds it.
@Suite("Outbox: refused discovery requests")
struct OutboxDiscoveryTests {
    private let position = HubRecoveryPosition(identity: "synthetic-hub", generation: 1, revision: 4)

    private struct Rig {
        let store: PhoneStore
        let hub = DiscoveryHub()
        let clock = OutboxClock()
        let retries = RetryRecorder()
        let outbox: StoreOutbox

        init() throws {
            store = try PhoneStore.inMemory(clock: clock.function)
            outbox = StoreOutbox(
                store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
                now: clock.function, sleep: retries.sleep, fault: nil)
        }

        /// One batch, unsplit, unsent in this flush, and a retry scheduled.
        func expectBackedOff(points: Int) async throws {
            let operations = try await store.operations()
            #expect(operations.count == 1)
            #expect(operations.first?.pointCount == points)
            #expect(operations.first?.state == .inFlight)
            #expect(await outbox.nextRetry != nil)
        }
    }

    @Test(arguments: discoveryFailures)
    func aRefusedProtocolChoiceNeverSplitsAnUnboundBatch(_ error: HubError) async throws {
        let rig = try Rig()
        _ = try await rig.store.pointSink.commit(outboxTrack(from: 0, count: 1_000), origin: .phone, endOfStream: true)
        await rig.hub.fail(.protocolChoice, with: error)
        await rig.outbox.flush()
        try await rig.expectBackedOff(points: 1_000)
        #expect(await rig.hub.failed == 1)
        #expect(await rig.hub.base.ingestCalls == 0)

        await rig.hub.heal()
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.base.calls == [.ingest(1_000)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test(arguments: discoveryFailures)
    func aRefusedStatusCheckNeverSplitsAManagedBatch(_ error: HubError) async throws {
        let rig = try Rig()
        await rig.hub.base.setRecovery(.managed(position))
        let accepted = position
        _ = try await rig.store.pointSink(managedInputPosition: { accepted })
            .commit(outboxTrack(from: 0, count: 4), origin: .phone, endOfStream: true)
        await rig.hub.fail(.status, with: error)
        await rig.outbox.flush()
        try await rig.expectBackedOff(points: 4)
        #expect(await rig.hub.base.ingestCalls == 0)

        await rig.hub.heal()
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.base.calls == [.ingest(4)])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test(arguments: discoveryFailures)
    func aRefusedReceiptReadKeepsTheBatchWholeAfterALostReply(_ error: HubError) async throws {
        let rig = try Rig()
        await rig.hub.base.setRecovery(.managed(position))
        let accepted = position
        _ = try await rig.store.pointSink(managedInputPosition: { accepted })
            .commit(outboxTrack(from: 0, count: 4), origin: .phone, endOfStream: true)
        await rig.hub.base.script(.applyThenLose)
        await rig.outbox.flush()
        await rig.hub.fail(.receipt, with: error)
        await rig.outbox.flush(trigger: .relaunch)
        try await rig.expectBackedOff(points: 4)
        #expect(await rig.hub.failed == 1)

        await rig.hub.heal()
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.base.calls == [.ingest(4)], "the receipt settles it")
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func aRefusalOfTheSubmittedBatchStillHoldsOnlyTheRefusedPoint() async throws {
        let rig = try Rig()
        let points = outboxTrack(from: 0, count: 4)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        await rig.hub.base.refuse([points[2]])
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().quarantinedPoints == 1)
        #expect(await rig.hub.base.stored.count == 3)
    }
}
