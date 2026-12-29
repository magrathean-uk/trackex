import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHubClient

/// Every managed write the phone sends, each with a reply that is valid apart from what a test changes.
enum RevisionWrite: CaseIterable, Sendable {
    case ingest, watchGapIngest, importUndo, dayDeletion, areaDeletion

    var counts: [String: any Sendable] {
        switch self {
        case .ingest, .watchGapIngest: ["result": "ok", "received": 1]
        case .importUndo: ["deleted": 1, "kept": 0]
        case .dayDeletion, .areaDeletion: ["deleted": 1]
        }
    }

    /// Count fields that must each make the reply unusable.
    var badCounts: [[String: (any Sendable)?]] {
        switch self {
        case .ingest, .watchGapIngest:
            [["received": nil], ["received": 0], ["received": 2], ["result": nil], ["result": "refused"]]
        case .importUndo:
            [["deleted": nil], ["deleted": -1], ["kept": nil], ["kept": -1]]
        case .dayDeletion, .areaDeletion:
            [["deleted": nil], ["deleted": -1]]
        }
    }

    func send(_ client: HubClient) async throws {
        let identity = UploadIdentity(install: "phone-1")
        switch self {
        case .ingest:
            try await client.ingest([samplePoint()], identity: identity)
        case .watchGapIngest:
            var watch = samplePoint(source: .watch)
            watch.uploadDeviceID = "watch-1"
            let gap = WatchPrivacyGap(deviceID: "watch-1", afterMilliseconds: watch.timestamp.epochMilliseconds - 1)
            try await client.ingest([watch], identity: identity, watchPrivacyGaps: [gap])
        case .importUndo:
            _ = try await client.deleteKeys(source: .gpx, run: "run-1", timestamps: [samplePoint().timestamp])
        case .dayDeletion:
            _ = try await client.deleteDay(LocalDay(year: 2026, month: 6, day: 14)!)
        case .areaDeletion:
            let circle = ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 20)
            _ = try await client.deleteArea(circle)
        }
    }
}

/// A synthetic managed hub whose next write reply is set by the test. The write is authorised at revision 13 of
/// generation 2.
private struct RevisionRig {
    private struct Reply {
        var fields: Data = Data("{}".utf8)
        var generation: UInt64 = 2
        var head: UInt64 = 15
    }

    static let position = HubRecoveryPosition(identity: "fixture-hub", generation: 2, revision: 13)

    let write: RevisionWrite
    let client: HubClient
    let stub: TLSStub

    private final class Box: Sendable {
        let value = Mutex(Reply())
    }

    private let box: Box

    init(_ write: RevisionWrite) async throws {
        let box = Box()
        let (client, stub) = try await paired { request in
            let isStatus = request.path == "/v1/history/status"
            let current = box.value.withLock { $0 }
            let body = isStatus ? Data("{}".utf8) : current.fields
            return .json(200, String(bytes: body, encoding: .utf8) ?? "", headers: [
                "Trackex-Recovery-Id": "fixture-hub",
                "Trackex-Restore-Generation": String(isStatus ? 2 : current.generation),
                "Trackex-History-Revision": String(isStatus ? 13 : current.head)
            ])
        }
        _ = try await client.historyStatus()
        self.write = write
        self.client = client
        self.stub = stub
        self.box = box
    }

    func answer(
        applied: UInt64?, receiptID: String? = "operation-1", changing: [String: (any Sendable)?] = [:],
        generation: UInt64 = 2, head: UInt64 = 15
    ) throws {
        var fields: [String: Any] = write.counts
        fields["receipt_id"] = receiptID
        fields["applied_revision"] = applied
        for (key, value) in changing { fields[key] = value }
        let body = try JSONSerialization.data(withJSONObject: fields)
        box.value.withLock { $0 = .init(fields: body, generation: generation, head: head) }
    }

    /// Sends the write under the same binding each time, as a retry does, and requires that it reached the hub.
    func send() async throws {
        let before = stub.requests.count
        defer { #expect(stub.requests.count == before + 1) }
        let binding = HubRecoveryMutation(position: Self.position, operationID: "operation-1")
        try await HubRecoveryMutation.$current.withValue(binding) { try await write.send(client) }
    }
}

@Suite struct HubAppliedRevisionTests {
    @Test(arguments: RevisionWrite.allCases)
    func aWriteIsAcknowledgedOnlyByARevisionNewerThanItsAuthorisation(_ write: RevisionWrite) async throws {
        let rig = try await RevisionRig(write)
        // Missing, zero, older, the authorising revision itself and one the hub has not reached.
        for applied: UInt64? in [nil, 0, 12, 13, 16] {
            try rig.answer(applied: applied)
            await #expect(throws: HubError.malformedReply, "applied \(String(describing: applied))") {
                try await rig.send()
            }
        }
        for applied: UInt64 in [14, 15] {
            try rig.answer(applied: applied)
            try await rig.send()
        }
    }

    @Test(arguments: RevisionWrite.allCases)
    func aRepeatedReceiptKeepsTheOriginalLowerBoundAsTheHeadMovesOn(_ write: RevisionWrite) async throws {
        let rig = try await RevisionRig(write)
        for head: UInt64 in [14, 20] {
            try rig.answer(applied: 14, head: head)
            try await rig.send()
        }
        for applied: UInt64 in [12, 13] {
            try rig.answer(applied: applied, head: 20)
            await #expect(throws: HubError.malformedReply) { try await rig.send() }
            await #expect(throws: HubError.malformedReply) { try await rig.send() }
        }
    }

    @Test(arguments: RevisionWrite.allCases)
    func aNewerRevisionDoesNotExcuseAWrongIDOrCount(_ write: RevisionWrite) async throws {
        let rig = try await RevisionRig(write)
        for receiptID: String? in [nil, "", "operation-2"] {
            try rig.answer(applied: 14, receiptID: receiptID)
            await #expect(throws: HubError.malformedReply) { try await rig.send() }
        }
        for changing in write.badCounts {
            try rig.answer(applied: 14, changing: changing)
            await #expect(throws: HubError.malformedReply, "\(changing)") { try await rig.send() }
        }
    }

    @Test(arguments: RevisionWrite.allCases)
    func aDirectReplyFromAnotherGenerationIsNotAnAcknowledgement(_ write: RevisionWrite) async throws {
        let rig = try await RevisionRig(write)
        let changed = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        for generation: UInt64 in [1, 3] {
            try rig.answer(applied: 14, generation: generation)
            await #expect(throws: changed) { try await rig.send() }
        }
    }
}

/// A synthetic hub for one outbox batch: the upload reply and the later receipt name the same applied revision.
private final class BatchHub: Sendable {
    private struct State {
        var generation = 2
        var head = 13
        var dropsUpload = false
    }

    private let state = Mutex(State())
    let applied: Int

    init(applied: Int) { self.applied = applied }

    /// The upload fails after the hub applied it, and the hub is then restored into the next generation.
    func loseReply() { state.withLock { $0.dropsUpload = true } }
    func restore() { state.withLock { $0.generation = 3; $0.head = 15 } }

    func reply(to request: StubRequest) -> StubResponse {
        let current = state.withLock { $0 }
        var status = 200
        var head = current.head
        var body = "{}"
        if request.path == "/v1/ingest/overland" {
            head = max(head, 14)
            let operation = request.header("Trackex-Operation-Id") ?? ""
            body = #"{"result":"ok","received":1,"receipt_id":"\#(operation)","applied_revision":\#(applied)}"#
            if current.dropsUpload { (status, body) = (503, #"{"error":{"code":"temporary","message":"fixture"}}"#) }
        } else if request.path.hasPrefix("/v1/history/inputs/") {
            head = max(head, 14)
            let operation = String(request.path.split(separator: "/").last ?? "")
            body = """
                {"recovery_id":"fixture-hub","operation_id":"\(operation)","generation":2,"revision":\(applied),
                 "received":1,"added":1,"dropped_deleted":0,"breaks":0}
                """
        }
        return .json(status, body, headers: [
            "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": String(current.generation),
            "Trackex-History-Revision": String(head)
        ])
    }
}

@Suite struct OutboxAppliedRevisionTests {
    private struct Rig {
        let store: PhoneStore
        let outbox: StoreOutbox
        let stub: TLSStub

        init(_ hub: BatchHub) async throws {
            let (client, stub) = try await paired { request in hub.reply(to: request) }
            self.stub = stub
            store = try PhoneStore.inMemory()
            outbox = StoreOutbox(store: store, hub: client, deviceID: outboxDeviceID, sleep: RetryRecorder().sleep)
            let position = HubRecoveryPosition(identity: "fixture-hub", generation: 2, revision: 13)
            let sink = store.pointSink(managedInputPosition: { position })
            _ = try await sink.commit(outboxTrack(from: 0, count: 1), origin: .phone, endOfStream: true)
        }

        var uploads: Int { stub.requests.filter { $0.path == "/v1/ingest/overland" }.count }
        var receiptReads: Int { stub.requests.filter { $0.path.hasPrefix("/v1/history/inputs/") }.count }
    }

    @Test(arguments: [12, 13])
    func aStaleDirectReplyAndItsReceiptBothLeaveThePointOnThePhone(applied: Int) async throws {
        let rig = try await Rig(BatchHub(applied: applied))

        await rig.outbox.flush(trigger: .relaunch)
        #expect(rig.uploads == 1)
        #expect(try await rig.store.pendingPoints().count == 1)

        await rig.outbox.flush(trigger: .relaunch)
        #expect(rig.uploads == 1 && rig.receiptReads == 1)
        #expect(try await rig.store.pendingPoints().count == 1)
        #expect(try await rig.store.operations().contains {
            $0.state == .quarantined && $0.errorCode == "input_recovery_unproved"
        })
    }

    @Test(arguments: [13, 14])
    func aReceiptFromAnEarlierGenerationMustStillBeNewerThanTheAuthorisation(applied: Int) async throws {
        let hub = BatchHub(applied: applied)
        hub.loseReply()
        let rig = try await Rig(hub)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(rig.uploads == 1)
        hub.restore()

        await rig.outbox.flush(trigger: .relaunch)

        #expect(rig.uploads == 1 && rig.receiptReads == 1)
        #expect(try await rig.store.pendingPoints().count == (applied > 13 ? 0 : 1))
    }
}
