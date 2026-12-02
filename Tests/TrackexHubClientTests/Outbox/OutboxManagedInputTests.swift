import Foundation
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
