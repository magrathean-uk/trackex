import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

func syntheticInputReceipt(_ binding: HubRecoveryMutation, count: Int) throws -> HubInputReceipt {
    let position = binding.position
    let data = Data("""
        {"recovery_id":"\(position.identity)","operation_id":"\(binding.operationID)",
         "generation":\(position.generation),"revision":\(position.revision + 1),
         "received":\(count),"added":\(count),"dropped_deleted":0,"breaks":0}
        """.utf8)
    return try JSONDecoder().decode(HubInputReceipt.self, from: data)
}

@Suite struct OutboxManagedInputTests {
    private let old = HubRecoveryPosition(identity: "synthetic-hub", generation: 1, revision: 4)
    private let restored = HubRecoveryPosition(identity: "synthetic-hub", generation: 2, revision: 9)

    @Test func changedBatchAfterMissingReceiptGetsNewOperation() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        let points = outboxTrack(from: 20, count: 3)
        let accepted = old
        _ = try await rig.store.pointSink(managedInputPosition: { accepted }).commit(points, origin: .phone, endOfStream: true)
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        let first = try #require(await rig.hub.inputBindings.first)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: ZoneCircle(
            centre: points[2].coordinate, radiusMetres: 20)))
        rig.clock.advance(5)
        await rig.outbox.flush()
        let attempts = await rig.hub.inputBindings
        #expect(attempts.count == 2)
        #expect(attempts.last?.operationID != first.operationID)
        #expect(try await rig.store.pendingPoints().isEmpty)
        let binding = HubRecoveryMutation(position: old, operationID: UUID().uuidString)
        let deletion = try await rig.store.deleteLocally(.day(outboxDay1), recovery: binding)
        #expect(try await rig.store.recoveryDeleteOwnOperations(deletion.id.rawValue).contains(first.operationID))
    }

    @Test func advancedAcceptanceRevisionBindsAtVerifiedRevision() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        let advanced = HubRecoveryPosition(identity: old.identity, generation: old.generation, revision: old.revision + 1)
        await rig.hub.setAcceptance(HubInputAcceptance(position: advanced, recordedAtOrAfter: Date(timeIntervalSince1970: outboxNoon)))
        try await rig.commit(outboxTrack(from: 20, count: 1))
        await rig.outbox.flush()
        #expect(await rig.hub.inputBindings.first?.position == old)
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func receiptSettlesDeleteWhenClientReportsPairingRace() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        await rig.hub.setCachedAcceptance(old)
        let ticket = try await rig.coordinator().delete(.day(outboxDay1))
        await rig.hub.script(.applyThenReject)
        await rig.outbox.flush()
        #expect(try await rig.store.operation(ticket.id.rawValue)?.state == .acknowledged)
    }

    @Test func deletionPersistsAnAttemptedInputAcrossReopen() async throws {
        let database = try OutboxDatabase()
        let rig = try OutboxRig(store: database.open())
        await rig.hub.setRecovery(.managed(old))
        let accepted = old
        let sink = rig.store.pointSink(managedInputPosition: { accepted })
        _ = try await sink.commit(outboxTrack(from: 20, count: 1), origin: .phone, endOfStream: true)
        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        let input = try #require(await rig.hub.inputBindings.first)
        let ticket = try await rig.coordinator().delete(.day(outboxDay1))
        let reopened = try database.open()
        #expect(try await reopened.recoveryDeleteOwnOperations(ticket.id.rawValue) == [input.operationID])
        #expect(try await reopened.recoveryDelete(ticket.id.rawValue)?.position == old)
    }

    @Test func deletionIncludesAnInputInFlightAtTheTap() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        await rig.hub.setCachedAcceptance(old)
        let accepted = old
        let sink = rig.store.pointSink(managedInputPosition: { accepted })
        _ = try await sink.commit(outboxTrack(from: 20, count: 1), origin: .phone, endOfStream: true)
        await rig.hub.hold()
        let flush = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()
        let input = try #require(await rig.hub.inputBindings.first)
        let ticket = try await rig.coordinator().delete(.day(outboxDay1))
        #expect(try await rig.store.recoveryDeleteOwnOperations(ticket.id.rawValue) == [input.operationID])
        await rig.hub.setRecovery(.managed(.init(identity: old.identity, generation: old.generation, revision: old.revision + 1)))
        await rig.hub.release()
        await flush.value
        #expect(try await rig.store.recoveryDeleteOwnOperations(ticket.id.rawValue) == [input.operationID])
        #expect(await rig.hub.deletionOwnOperations.last == [input.operationID])
        #expect(await rig.hub.stored.isEmpty)
    }

    @Test func deletionSealsTheProvedLaterInputBeforeSending() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        let accepted = old
        let sink = rig.store.pointSink(managedInputPosition: { accepted })
        _ = try await sink.commit(outboxTrack(from: 20, count: 1), origin: .phone, endOfStream: true)
        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        let input = try #require(await rig.hub.inputBindings.first)
        await rig.hub.setCachedAcceptance(old)
        await rig.hub.setRecovery(.managed(.init(identity: old.identity, generation: old.generation, revision: old.revision + 1)))
        let ticket = try await rig.coordinator().delete(.day(outboxDay1))
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await rig.store.recoveryDeleteOwnOperationsSealed(ticket.id.rawValue))
        #expect(try await rig.store.recoveryDeleteOwnOperations(ticket.id.rawValue) == [input.operationID])
        #expect(await rig.hub.deletionOwnOperations.last == [input.operationID])
        #expect(await rig.hub.stored.isEmpty)
    }

    @Test func aRestoredReceiptSettlesALostReplyWhileUnprovedInputStaysLocal() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        let accepted = HubInputAcceptance(position: old, recordedAtOrAfter: Date(timeIntervalSince1970: outboxNoon + 600))
        let sink = rig.store.pointSink(managedInputAcceptance: { accepted })
        let earlier = outboxTrack(from: 0, count: 1)
        let later = outboxTrack(from: 900, count: 2)
        _ = try await sink.commit(earlier + later, origin: .phone, endOfStream: true)

        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        let submitted = try #require(await rig.hub.inputBindings.first)
        #expect(submitted.position == old)
        #expect(await rig.hub.stored.count == later.count)
        #expect(try await rig.store.pendingPoints().count == 3)

        await rig.hub.setRecovery(.managed(restored))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.inputReceiptQueries == [submitted.operationID])
        #expect(await rig.hub.calls == [.ingest(2)])
        let retained = try #require(try await rig.store.operations().first)
        #expect(retained.state == .quarantined && retained.errorCode == "input_recovery_unproved")
        #expect(try await rig.store.pendingPoints().map(\.timestamp) == earlier.map(\.timestamp))
    }

    @Test func aLostManagedWatchGapReplyRetiresTheExactMarkerFromItsReceipt() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(old))
        let sink = rig.store.pointSink(managedInputPosition: { old })
        let install = UUID()
        var interior = outboxTrack(from: 10, count: 1, startMetres: 150)[0]
        interior.source = .watch
        var successor = outboxTrack(from: 30, count: 1, startMetres: 300)[0]
        successor.source = .watch
        let deletion = try await rig.store.deleteLocally(.area(ZoneCircle(centre: interior.coordinate, radiusMetres: 20)))
        try await rig.store.markInFlight(deletion.id.rawValue)
        try await rig.store.acknowledgeDelete(deletion.id.rawValue, hubDeleted: 0)
        _ = try await sink.commit([interior, successor], origin: .watch(WatchBatchKey(installID: install, seq: 1)),
                                  endOfStream: true)
        #expect(try await rig.store.pendingPoints().first?.breakBefore == true)
        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        let binding = try #require(await rig.hub.inputBindings.first)
        let gap = WatchPrivacyGap(deviceID: install.uuidString, afterMilliseconds: interior.timestamp.epochMilliseconds)
        #expect(await rig.hub.submittedWatchPrivacyGaps == [[gap]])
        await rig.hub.setRecovery(.managed(restored))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.inputReceiptQueries == [binding.operationID])
        #expect(await rig.hub.submittedWatchPrivacyGaps == [[gap]])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func aTemporaryFailureReusesTheOriginalOperationWithinItsGeneration() async throws {
        let rig = try OutboxRig()
        let accepted = old
        let sink = rig.store.pointSink(managedInputPosition: { accepted })
        _ = try await sink.commit(outboxTrack(from: 20, count: 1), origin: .phone, endOfStream: true)
        await rig.hub.setRecovery(.managed(old))
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        let first = try #require(await rig.hub.inputBindings.first)

        rig.clock.advance(5)
        await rig.outbox.flush()
        let sent = await rig.hub.inputBindings
        #expect(sent.map(\.operationID) == [first.operationID, first.operationID])
        #expect(sent.map(\.position) == [old, old])
        #expect(await rig.hub.inputReceiptQueries == [first.operationID])
        #expect(try await rig.store.pendingPoints().isEmpty)
    }

    @Test func pairingToAnotherRecoveryIdentityDoesNotSendTheOriginalPendingBody() async throws {
        let database = try OutboxDatabase()
        let source = try OutboxRig(store: database.open())
        let accepted = old
        let sourceSink = source.store.pointSink(managedInputPosition: { accepted })
        let earlier = outboxTrack(from: 0, count: 1)
        _ = try await sourceSink.commit(earlier, origin: .phone, endOfStream: true)
        await source.hub.setRecovery(.managed(old))
        await source.hub.script(.fail(.unreachable))
        await source.outbox.flush()
        let original = try #require(await source.hub.inputBindings.first)

        let newPosition = HubRecoveryPosition(identity: "separate-hub", generation: 1, revision: 6)
        let replacement = try OutboxRig(store: database.open())
        await replacement.hub.setRecovery(.managed(newPosition))
        let replacementSink = replacement.store.pointSink(managedInputPosition: { newPosition })
        let later = outboxTrack(from: 1200, count: 1)
        _ = try await replacementSink.commit(later, origin: .phone, endOfStream: true)
        await replacement.outbox.flush()

        #expect(await replacement.hub.inputReceiptQueries.isEmpty)
        let fresh = try #require(await replacement.hub.inputBindings.first)
        #expect(fresh.operationID != original.operationID && fresh.position == newPosition)
        #expect(await replacement.hub.stored.keys.map(\.timestamp) == later.map(\.timestamp))
        #expect(try await replacement.store.pendingPoints().map(\.timestamp) == earlier.map(\.timestamp))
    }
}

@Suite struct LegacyManagedInputTests {
    @Test func unboundRelaunchRowsAreSplitAtThePersistedBoundaryAndSendAgainRetries() async throws {
        let secure = InMemorySecureItemStore()
        let (original, stub) = try await paired(secure: secure) { request in
            let headers = ["Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": "2",
                           "Trackex-History-Revision": request.path == "/v1/history/status" ? "13" : "14"]
            if request.path == "/v1/history/status" { return .json(200, "{}", headers: headers) }
            let operation = request.header("Trackex-Operation-Id") ?? "missing"
            return .json(200, "{\"result\":\"ok\",\"received\":1,\"receipt_id\":\"\(operation)\",\"applied_revision\":14}",
                         headers: headers)
        }
        _ = try await original.historyStatus()
        let cutoff = try #require(await original.inputAcceptance()?.recordedAtOrAfter)
        let database = try OutboxDatabase()
        let offline = try database.open()
        var early = samplePoint()
        early.timestamp = cutoff.addingTimeInterval(-60)
        var later = samplePoint()
        later.timestamp = cutoff.addingTimeInterval(60)
        _ = try await offline.pointSink.commit([early, later], origin: .phone, endOfStream: true)
        let relaunched = HubClient(secureStore: secure, requestTimeout: 5)
        let store = try database.open()
        let outbox = StoreOutbox(store: store, hub: relaunched, deviceID: outboxDeviceID)
        // Simulate the old build's permanent hold before the owner taps Send again.
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.quarantine(batch.id, errorCode: "input_recovery_unproved")
        #expect(try await outbox.sendQuarantinedAgain() == 1)
        let uploads = stub.requests.filter { $0.path == "/v1/ingest/overland" }
        #expect(uploads.count == 1)
        let sent = try OverlandCodec.decode(try #require(uploads.first).body)
        #expect(sent.map(\.point.timestamp.epochMilliseconds) == [later.timestamp.epochMilliseconds])
        #expect(try await store.pendingPoints().map(\.timestamp.epochMilliseconds) == [early.timestamp.epochMilliseconds])
        #expect(try await store.operations().contains { $0.state == .quarantined && $0.errorCode == "input_recovery_unproved" })
    }

    @Test func generationChangeQuarantinesRowsBoundDuringAnEarlierAttempt() async throws {
        let secure = InMemorySecureItemStore()
        let generation = Mutex(false)
        let (original, stub) = try await paired(secure: secure) { request in
            let changed = generation.withLock { $0 }
            let headers = ["Trackex-Recovery-Id": "current-hub", "Trackex-Restore-Generation": changed ? "3" : "2",
                           "Trackex-History-Revision": changed ? "14" : "13"]
            if request.path == "/v1/history/status" { return .json(200, "{}", headers: headers) }
            if request.path.hasPrefix("/v1/history/inputs/") {
                return .json(404, #"{"error":{"code":"not_found","message":"unknown operation"}}"#, headers: headers)
            }
            return .json(503, #"{"error":{"code":"temporary","message":"try again"}}"#, headers: headers)
        }
        _ = try await original.historyStatus()
        let database = try OutboxDatabase()
        let offline = try database.open()
        var point = samplePoint()
        point.timestamp = Date().addingTimeInterval(1)
        _ = try await offline.pointSink.commit([point], origin: .phone, endOfStream: true)
        let store = try database.open()
        let first = StoreOutbox(store: store, hub: HubClient(secureStore: secure, requestTimeout: 5), deviceID: outboxDeviceID)
        await first.flush(trigger: .relaunch)
        #expect(stub.requests.filter { $0.path == "/v1/ingest/overland" }.count == 1)
        generation.withLock { $0 = true }
        let retry = StoreOutbox(store: store, hub: HubClient(secureStore: secure, requestTimeout: 5), deviceID: outboxDeviceID)
        await retry.flush(trigger: .relaunch)
        #expect(stub.requests.filter { $0.path == "/v1/ingest/overland" }.count == 1)
        #expect(try await store.pendingPoints().count == 1)
        #expect(try await store.operations().contains { $0.state == .quarantined && $0.errorCode == "input_recovery_unproved" })
    }
}
