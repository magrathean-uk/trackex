import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// A hub with managed history refuses a batch whole, and the phone holds back what that hub could not prove.
@Suite struct OutboxManagedRefusalTests {
    private let position = HubRecoveryPosition(identity: "synthetic-hub", generation: 1, revision: 4)

    @Test func oneRefusedPointOfAManagedBatchDoesNotHoldTheOthers() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(position))
        let points = outboxTrack(from: 20, count: 5)
        await rig.hub.refuse([points[2]])
        let accepted = position
        _ = try await rig.store.pointSink(managedInputPosition: { accepted }).commit(points, origin: .phone, endOfStream: true)
        await rig.outbox.flush()

        let sent = await rig.hub.stored.keys.map(\.timestamp).sorted()
        #expect(sent == points.map(\.timestamp).filter { $0 != points[2].timestamp })
        let status = try await rig.outbox.status()
        #expect(status.quarantinedPoints == 1 && status.quarantineReasons == ["invalid_body"])
        #expect(status.pendingPoints == 1)
        let operations = await rig.hub.inputBindings.map(\.operationID)
        #expect(Set(operations).count == operations.count, "each half is an operation of its own")
    }

    @Test func sendAgainNeverCallsPointsThePhoneHoldsBackRefused() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(position))
        // Recorded with no position the hub could prove, so they are never sent.
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.outbox.flush()
        #expect(try await rig.outbox.status().unprovedPoints == 3)

        let moved = try await rig.outbox.sendQuarantinedAgain()
        #expect(moved == 1)
        #expect(await rig.hub.ingestCalls == 0)
        let result = SendAgainState.result(moved: moved, after: try await rig.outbox.status())
        #expect(result == .heldHere(points: 3))
        let message = try #require(SendAgainState.finished(result).message)
        #expect(message.contains("holding back 3 points") && message.contains("did not refuse"))
    }

    /// A real refusal next to them counts only its own points.
    @Test func aRefusalNextToHeldPointsCountsOnlyItsOwn() {
        let status = OutboxStatus(
            pendingPoints: 5, quarantinedOperations: 2, quarantinedPoints: 5,
            quarantineReasons: [OutboxStatus.unprovedInputCode, "invalid_body"], unprovedPoints: 3)
        #expect(SendAgainState.result(moved: 2, after: status) == .refusedAgain(points: 2))
    }
}
