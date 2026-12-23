// swiftlint:disable file_length
import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHubClient

private let recoveryDay = LocalDay(year: 2026, month: 6, day: 14)!

@Suite struct HubCredentialEraseTests {
    @Test func eraseRemovesBothPairingAndRecoveryAccounts() throws {
        let items = InMemorySecureItemStore()
        let store = HubCredentialStore(secureStore: items)
        let credential = HubDeviceCredential(
            hubURL: try #require(URL(string: "https://hub.example.test:8443")), tlsPin: String(repeating: "a", count: 64),
            deviceID: UUID(), bearer: "fixture-bearer", expiresAt: Date().addingTimeInterval(3600))
        try store.save(credential)
        try store.markHistoryHeld(ifStill: credential)
        #expect(try items.load(account: HubCredentialStore.account) != nil)
        #expect(try items.load(account: "history.recovery.v1") != nil)

        try store.erase()

        #expect(try items.load(account: HubCredentialStore.account) == nil)
        #expect(try items.load(account: "history.recovery.v1") == nil)
        #expect(!store.managedHistoryKnown())
    }
}

@Suite struct HubClientRecoveryTests {
    @Test func recoveryStatusUsesThePinnedBearerAndAllThreeHeaders() async throws {
        let (client, stub) = try await paired { _ in
            .json(200, "{}", headers: [
                "Trackex-Recovery-Id": "fixture-recovery-id", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": "13"
            ])
        }
        #expect(try await client.historyStatus() == .managed(.init(identity: "fixture-recovery-id", generation: 2, revision: 13)))
        let pairing = try #require(stub.requests.first)
        #expect(pairing.header("Trackex-Recovery") == "1")
        let status = try #require(stub.requests.last)
        #expect(status.target == "/v1/history/status")
        #expect(status.header("Trackex-Recovery") == "1")
        #expect(status.header("Authorization")?.hasPrefix("Bearer ") == true)
    }

    @Test func aMissingLegacyEndpointIsDifferentFromAHeldOrIncompleteRecoveryReply() async throws {
        let (legacy, legacyStub) = try await paired { _ in
            .json(404, #"{"error":{"code":"not_found","message":"unknown route"}}"#)
        }
        #expect(try await legacy.historyStatus() == .legacy)
        #expect(legacyStub.requests.last?.target == "/v1/history/status")
        let (partial, partialStub) = try await paired { _ in
            .json(200, "{}", headers: ["Trackex-Recovery-Id": "fixture-recovery-id"])
        }
        await #expect(throws: HubError.malformedReply) { try await partial.historyStatus() }
        #expect(partialStub.requests.count == 2)
        let (held, heldStub) = try await paired { _ in
            .json(503, #"{"error":{"code":"history_unavailable","message":"held"}}"#)
        }
        await #expect(throws: HubError.server(status: 503, code: "history_unavailable")) { try await held.historyStatus() }
        #expect(await held.managedHistoryKnown())
        #expect(heldStub.requests.count == 2)
    }

    @Test func acceptedInputNeedsProofForThisPairingAndProcessBeforeTheBodyCanLeave() async throws {
        let secure = InMemorySecureItemStore()
        let expected = HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired(secure: secure) { request in
            let isStatus = request.path == "/v1/history/status"
            return .json(200, isStatus ? "{}" : #"{"result":"ok","received":1,"receipt_id":"input-1","applied_revision":14}"#,
                         headers: ["Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": "2",
                                   "Trackex-History-Revision": isStatus ? "13" : "14"])
        }
        #expect(await client.inputAcceptance() == nil)
        _ = try await client.historyStatus()
        #expect(await client.inputAcceptance()?.position == expected)
        let cutoff = try #require(await client.inputAcceptance()?.recordedAtOrAfter)

        let relaunched = HubClient(secureStore: secure, requestTimeout: 5)
        #expect(await relaunched.inputAcceptance()?.position == expected)
        let binding = HubRecoveryMutation(position: expected, operationID: "input-1")
        try await HubRecoveryMutation.$current.withValue(binding) {
            let points = [samplePoint()]
            let identity = UploadIdentity(install: "fixture-phone")
            let changed = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            await #expect(throws: changed) { try await relaunched.ingest(points, identity: identity) }
            #expect(stub.requests.count == 2)
            try await client.ingest(points, identity: identity)
        }
        #expect(stub.requests.last?.header("Trackex-Operation-Id") == "input-1")
        _ = try await relaunched.historyStatus()
        #expect(await relaunched.inputAcceptance()?.recordedAtOrAfter == cutoff)
        try await client.forgetPairing()
        #expect(await client.inputAcceptance() == nil)
    }

    @Test func relaunchedOfflineInputUploadsAfterGenerationIsReproved() async throws {
        let secure = InMemorySecureItemStore()
        let position = HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired(secure: secure) { _ in
            .json(200, "{}", headers: ["Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": "2",
                                       "Trackex-History-Revision": "13"])
        }
        _ = try await client.historyStatus()
        let relaunched = HubClient(secureStore: secure, requestTimeout: 5)
        let rig = try OutboxRig()
        await rig.hub.setRecoveryError(.unreachable)
        let sink = rig.store.pointSink(managedInputAcceptance: { await relaunched.inputAcceptance() })
        var point = samplePoint()
        point.timestamp = Date().addingTimeInterval(1)
        _ = try await sink.commit([point], origin: .phone, endOfStream: true)
        await rig.hub.setRecovery(.managed(position))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(1)])
        #expect(try await rig.store.pendingPoints().isEmpty)
        #expect(stub.requests.count == 2)
    }

    @Test func managedHistoryBindsRequestAndRejectsATileFromAnotherRevision() async throws {
        let expected = HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired { request in
            let revision = request.path == "/v1/days" ? "13" : "14"
            return .json(200, #"{"days":[],"cursor":null}"#, headers: [
                "Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": revision
            ])
        }
        try await HubRecoveryRead.$position.withValue(expected) {
            _ = try await client.days(from: recoveryDay, to: recoveryDay, cursor: nil, ifNoneMatch: nil)
            let error = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            await #expect(throws: error) { try await client.tileSummary(ifNoneMatch: "\"old-tag\"") }
        }
        let requests = Array(stub.requests.dropFirst())
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.header("Trackex-Recovery") == "1")
            #expect(request.header("Trackex-Recovery-Id") == "current-hub")
            #expect(request.header("Trackex-Restore-Generation") == "2")
            #expect(request.header("Trackex-History-Revision") == "13")
        }
    }

    @Test func recoveryStatusCannotGoBackwardsOrBecomeLegacyAfterRelaunch() async throws {
        let secure = InMemorySecureItemStore()
        let replies = Mutex(0)
        let (client, stub) = try await paired(secure: secure) { _ in
            let reply = replies.withLock { seen in seen += 1; return seen }
            if reply == 3 {
                return .json(404, #"{"error":{"code":"not_found","message":"unknown route"}}"#)
            }
            return .json(200, "{}", headers: [
                "Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": reply == 1 ? "2" : "1",
                "Trackex-History-Revision": reply == 1 ? "13" : "12"
            ])
        }
        let expected: HubHistoryStatus = .managed(.init(identity: "current-hub", generation: 2, revision: 13))
        #expect(try await client.historyStatus() == expected)
        let relaunched = HubClient(secureStore: secure, requestTimeout: 5)
        let error = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        await #expect(throws: error) { try await relaunched.historyStatus() }
        await #expect(throws: error) { try await relaunched.historyStatus() }
        #expect(stub.requests.count == 4)
    }

    @Test func aDeletionReceiptCanProveAnOperationFromAnEarlierGeneration() async throws {
        let expected = HubRecoveryPosition(identity: "fixture-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired { request in
            guard request.path == "/v1/history/deletions/delete-1" else {
                return .json(404, #"{"error":{"code":"not_found","message":"unknown operation"}}"#, headers: [
                    "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": "13"
                ])
            }
            return .json(200, """
                {"recovery_id":"fixture-hub","operation_id":"delete-1","generation":1,"revision":10,
                 "removed":3,"suppressed":4,"kept":2}
                """, headers: [
                    "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": "13"
                ])
        }
        let receipt = try #require(try await client.deletionReceipt("delete-1", at: expected))
        #expect(receipt.generation == 1 && receipt.revision == 10)
        #expect(receipt.removed == 3 && receipt.suppressed == 4 && receipt.kept == 2)
        #expect(try await client.deletionReceipt("other", at: expected) == nil)
        #expect(stub.requests.last?.header("Trackex-Restore-Generation") == "2")
    }

    @Test func inputReceiptCanConfirmAnEarlierGenerationWithoutReplayingData() async throws {
        let expected = HubRecoveryPosition(identity: "fixture-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired { request in
            guard request.path == "/v1/history/inputs/input-1" else {
                return .json(404, #"{"error":{"code":"not_found","message":"unknown operation"}}"#, headers: [
                    "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": "13"
                ])
            }
            return .json(200, """
                {"recovery_id":"fixture-hub","operation_id":"input-1","generation":1,"revision":10,
                 "received":5,"added":3,"dropped_deleted":1,"breaks":1}
                """, headers: [
                    "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": "2", "Trackex-History-Revision": "13"
                ])
        }
        let receipt = try #require(try await client.inputReceipt("input-1", at: expected))
        #expect(receipt.generation == 1 && receipt.revision == 10)
        #expect(receipt.received == 5 && receipt.added == 3 && receipt.droppedDeleted == 1)
        #expect(try await client.inputReceipt("other", at: expected) == nil)
        #expect(stub.requests.last?.header("Trackex-History-Revision") == "13")
    }

    @Test func anOlderHubCannotAcknowledgeAnUploadWithAWatchPrivacyGap() async throws {
        let (client, stub) = try await paired { _ in
            .json(404, #"{"error":{"code":"not_found","message":"unknown route"}}"#)
        }
        var watch = samplePoint(source: .watch)
        watch.uploadDeviceID = "watch-1"
        let gap = WatchPrivacyGap(deviceID: "watch-1", afterMilliseconds: watch.timestamp.epochMilliseconds - 1)
        let error = HubError.server(status: 503, code: "watch_privacy_gap_unavailable")
        await #expect(throws: error) {
            try await client.ingest([watch], identity: UploadIdentity(install: "phone-1"), watchPrivacyGaps: [gap])
        }
        let request = try #require(stub.requests.last)
        #expect(request.path == "/v1/ingest/watch-gaps")
        let body = try #require(String(data: request.body, encoding: .utf8))
        #expect(body.contains("watch_privacy_gaps") && body.contains("after_ms"))
        #expect(stub.requests.count == 2)
    }

    @Test func managedMutationRequiresAndVerifiesItsStableOperationID() async throws {
        let position = HubRecoveryPosition(identity: "fixture-hub", generation: 2, revision: 13)
        let (client, stub) = try await paired { request in
            let isStatus = request.path == "/v1/history/status"
            let body = isStatus ? "{}" : #"{"deleted":3,"suppressed":4,"receipt_id":"delete-1","applied_revision":14}"#
            return .json(200, body, headers: [
                "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": "2",
                "Trackex-History-Revision": isStatus ? "13" : "14"
            ])
        }
        #expect(try await client.historyStatus() == .managed(position))
        await #expect(throws: HubError.server(status: 503, code: "history_unavailable")) {
            try await client.deleteDay(recoveryDay)
        }
        #expect(stub.requests.count == 2)
        let binding = HubRecoveryMutation(position: position, operationID: "delete-1")
        let removed = try await HubRecoveryMutation.$current.withValue(binding) {
            try await client.deleteDay(recoveryDay)
        }
        #expect(removed == 3)
        #expect(stub.requests.last?.header("Trackex-Operation-Id") == "delete-1")
        #expect(String(data: try #require(stub.requests.last?.body), encoding: .utf8) == #"{"own_operations":[]}"#)
        #expect(stub.requests.last?.header("Trackex-Restore-Generation") == "2")
        let wrong = HubRecoveryMutation(position: position, operationID: "delete-2")
        await HubRecoveryMutation.$current.withValue(wrong) {
            await #expect(throws: HubError.malformedReply) { try await client.deleteDay(recoveryDay) }
        }
    }

    /// H4: the hub serves a fresh read at its current head, which an upload landing meanwhile moves on. Within
    /// the same identity and generation that later revision is accepted; a cursor continuation or a validator
    /// still needs the exact revision, and another generation is still a change.
    @Test func aFreshReadAcceptsALaterRevisionOfTheSameRecoveryOnly() async throws {
        let expected = HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 13)
        let generation = Mutex("2")
        let (client, stub) = try await paired { _ in
            .json(200, #"{"days":[],"cursor":null}"#, headers: [
                "Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": generation.withLock { $0 },
                "Trackex-History-Revision": "14"
            ])
        }
        let changed = HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        let served = HubRecoveryServed()
        try await HubRecoveryRead.$position.withValue(expected) {
            _ = try await HubRecoveryRead.$served.withValue(served) {
                try await client.days(from: recoveryDay, to: recoveryDay, cursor: nil, ifNoneMatch: nil)
            }
            #expect(served.position == HubRecoveryPosition(identity: "current-hub", generation: 2, revision: 14))
            await #expect(throws: changed) {
                try await client.days(from: recoveryDay, to: recoveryDay, cursor: "page-2", ifNoneMatch: nil)
            }
            await #expect(throws: changed) { try await client.tileSummary(ifNoneMatch: "\"old-tag\"") }
            generation.withLock { $0 = "3" }
            await #expect(throws: changed) {
                try await client.days(from: recoveryDay, to: recoveryDay, cursor: nil, ifNoneMatch: nil)
            }
        }
        #expect(stub.requests.count == 5)
    }
}

/// A synthetic managed hub that gives every accepted upload a revision of its own and keeps its receipt.
private final class JournalHub: Sendable {
    private struct State {
        var head: UInt64 = 4
        var inputs: [String: UInt64] = [:]
        var refusesUploads = false
        var failingReceipts: Set<String> = []
    }

    private let state = Mutex(State())

    var position: HubRecoveryPosition {
        HubRecoveryPosition(identity: "fixture-hub", generation: 2, revision: state.withLock { $0.head })
    }

    func refuseUploads(_ value: Bool) { state.withLock { $0.refusesUploads = value } }

    /// The next request for this receipt fails with a 503.
    func failReceiptOnce(_ operationID: String) { state.withLock { _ = $0.failingReceipts.insert(operationID) } }

    func reply(to request: StubRequest) -> StubResponse {
        let operation = request.header("Trackex-Operation-Id") ?? ""
        let asked = request.path.hasPrefix("/v1/history/inputs/") ? String(request.path.split(separator: "/").last ?? "") : ""
        return state.withLock { state -> StubResponse in
            var status = 200
            var body = "{}"
            if request.path == "/v1/ingest/overland" {
                if state.refusesUploads {
                    (status, body) = (400, Self.error("invalid_body"))
                } else {
                    state.head += 1
                    state.inputs[operation] = state.head
                    body = #"{"result":"ok","received":1,"receipt_id":"\#(operation)","applied_revision":\#(state.head)}"#
                }
            } else if request.method == "DELETE" {
                state.head += 1
                body = #"{"deleted":0,"suppressed":0,"receipt_id":"\#(operation)","applied_revision":\#(state.head)}"#
            } else if state.failingReceipts.remove(asked) != nil {
                (status, body) = (503, Self.error("temporary"))
            } else if let revision = state.inputs[asked] {
                body = """
                    {"recovery_id":"fixture-hub","operation_id":"\(asked)","generation":2,"revision":\(revision),
                     "received":1,"added":1,"dropped_deleted":0,"breaks":0}
                    """
            } else if request.path != "/v1/history/status" {
                (status, body) = (404, Self.error("not_found"))
            }
            return .json(status, body, headers: [
                "Trackex-Recovery-Id": "fixture-hub", "Trackex-Restore-Generation": "2",
                "Trackex-History-Revision": String(state.head)
            ])
        }
    }

    private static func error(_ code: String) -> String { #"{"error":{"code":"\#(code)","message":"fixture"}}"# }
}

/// F-001: a managed delete asks only for the receipts that can decide its own-operation list.
@Suite struct ManagedDeleteReceiptTests {
    private struct Rig {
        let hub: JournalHub
        let store: PhoneStore
        let outbox: StoreOutbox
        let stub: TLSStub

        init() async throws {
            let hub = JournalHub()
            let (client, stub) = try await paired { request in hub.reply(to: request) }
            self.hub = hub
            self.stub = stub
            store = try PhoneStore.inMemory()
            outbox = StoreOutbox(store: store, hub: client, deviceID: outboxDeviceID, sleep: RetryRecorder().sleep)
        }

        /// One synthetic point in a batch of its own, sent at once.
        func upload(_ index: Int) async throws {
            let position = hub.position
            let sink = store.pointSink(managedInputPosition: { position })
            _ = try await sink.commit(outboxTrack(from: Double(index) * 60, count: 1), origin: .phone, endOfStream: true)
            await outbox.flush(trigger: .relaunch)
        }

        func deleteDay(authorisedAt position: HubRecoveryPosition) async throws -> Int64 {
            let binding = HubRecoveryMutation(position: position, operationID: UUID().uuidString)
            return try await store.deleteLocally(.day(outboxDay1), recovery: binding).id.rawValue
        }

        /// The operation ID of every upload request, in order.
        var sent: [String] {
            stub.requests.filter { $0.path == "/v1/ingest/overland" }.compactMap { $0.header("Trackex-Operation-Id") }
        }

        /// The operation ID of every receipt asked for, in order.
        var asked: [String] {
            stub.requests.filter { $0.path.hasPrefix("/v1/history/inputs/") }.map { String($0.path.split(separator: "/").last ?? "") }
        }

        var deleteBodies: [String] {
            stub.requests.filter { $0.method == "DELETE" }.map { String(bytes: $0.body, encoding: .utf8) ?? "" }
        }
    }

    @Test func receiptsStopAtTheNewestUploadWithinTheAuthorisedRevision() async throws {
        let rig = try await Rig()
        for index in 0..<5 { try await rig.upload(index) }
        let authorised = rig.hub.position
        try await rig.upload(5)
        let sent = rig.sent
        try #require(sent.count == 6)
        let delete = try await rig.deleteDay(authorisedAt: authorised)
        #expect(try await rig.store.recoveryDeleteUncheckedInputs(delete) == Array(sent.reversed()))

        await rig.outbox.flush(trigger: .relaunch)

        #expect(rig.asked == [sent[5], sent[4]])
        #expect(rig.deleteBodies == [#"{"own_operations":["\#(sent[5])"]}"#])
        #expect(try await rig.store.recoveryDeleteOwnOperations(delete) == [sent[5]])
        #expect(try await rig.store.operation(delete)?.state == .acknowledged)
    }

    @Test func aRetryDoesNotAskAgainForReceiptsAlreadyProved() async throws {
        let rig = try await Rig()
        for index in 0..<3 { try await rig.upload(index) }
        rig.hub.refuseUploads(true)
        try await rig.upload(3)
        let sent = rig.sent
        try #require(sent.count == 4)
        let delete = try await rig.deleteDay(authorisedAt: rig.hub.position)
        rig.hub.failReceiptOnce(sent[3])

        await rig.outbox.flush(trigger: .relaunch)
        #expect(rig.asked == [sent[2], sent[3]])
        #expect(rig.deleteBodies.isEmpty)
        #expect(try await rig.store.recoveryDeleteOwnOperations(delete) == [sent[3]])

        await rig.outbox.flush(trigger: .relaunch)
        #expect(rig.asked == [sent[2], sent[3], sent[3]])
        #expect(rig.deleteBodies == [#"{"own_operations":[]}"#])
        #expect(try await rig.store.operation(delete)?.state == .acknowledged)
    }

    /// "Send again" gives a new batch the place of the refused one, ahead of a batch that landed before it, so its
    /// place alone must not settle it.
    @Test func aBatchSentAgainInAnEarlierPlaceIsStillListed() async throws {
        let rig = try await Rig()
        rig.hub.refuseUploads(true)
        try await rig.upload(0)
        rig.hub.refuseUploads(false)
        try await rig.upload(1)
        let authorised = rig.hub.position
        #expect(try await rig.outbox.sendQuarantinedAgain() == 1)
        let sent = rig.sent
        try #require(sent.count == 3)
        let delete = try await rig.deleteDay(authorisedAt: authorised)

        await rig.outbox.flush(trigger: .relaunch)

        #expect(rig.asked == [sent[1], sent[2], sent[0]])
        #expect(rig.deleteBodies == [#"{"own_operations":["\#(sent[2])"]}"#])
        #expect(try await rig.store.operation(delete)?.state == .acknowledged)
    }
}
