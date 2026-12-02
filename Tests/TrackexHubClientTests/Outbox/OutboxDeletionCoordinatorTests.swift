import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// `OutboxDeletionCoordinator`: local deletion first, the hub delete behind every earlier operation,
/// and `.pending` until the hub replied `{"deleted": n}`. Every test checks that nothing reports
/// success before that reply.
@Suite struct OutboxDeletionCoordinatorTests { // swiftlint:disable:this type_body_length
    private let day1Points = outboxTrack(from: 0, count: 3)
    private let day2Points = outboxTrack(from: 86_400, count: 2, startMetres: 3000)

    @Test func aQueuedBatchLosesTheDeletedPointsAndTheHubDeleteFollowsIt() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points + day2Points)
        let batch = try #require(try await rig.store.formBatch())
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay1))
        #expect(ticket.localDeleted == 3)
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))
        #expect(try await deletions.pending() == [ticket])
        #expect(try await rig.store.batchPoints(batch.id) == day2Points)

        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(2), .deleteDay(outboxDay1)])
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 0))
        #expect(try await deletions.pending().isEmpty)
    }

    @Test func anInFlightBatchFinishesBeforeTheHubDeleteAndTheStateWaitsForTheReply() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points + day2Points)
        await rig.hub.hold()
        let flush = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()

        // The default coordinator flushes after the local deletion; that flush coalesces.
        let deletions = rig.coordinator(flushOnDelete: true)
        let ticket = try await deletions.delete(.area(
            ZoneCircle(centre: Coordinate(latitude: outboxNorth(15), longitude: -30), radiusMetres: 20)))
        var updates = deletions.updates(for: ticket.id).makeAsyncIterator()
        #expect(await updates.next() == .pending(localDeleted: 3))
        #expect(ticket.localDeleted == 3)
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))
        #expect(await rig.hub.calls == [.ingest(5)], "the hub delete waits for the batch in flight")

        await rig.hub.release()
        await flush.value
        try await eventually("the hub delete") { try await deletions.pending().isEmpty }
        try await eventually("the survivor's break") { try await rig.store.pendingPoints().isEmpty }
        let calls = await rig.hub.calls
        #expect(calls.count == 3)
        #expect(calls.dropFirst().first.map { if case .deleteArea = $0 { true } else { false } } == true)
        // The survivor's break was planned while its batch was in flight, so it goes again with the flag (#84).
        #expect(calls.last == .ingest(1))
        // The hub had all five points from the batch; the area held three of them.
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 3))
        #expect(await rig.hub.stored.count == 2)
        #expect(await updates.next() == .confirmed(localDeleted: 3, hubDeleted: 3))
        #expect(await updates.next() == nil)
    }

    @Test func aRetriedBatchIsResentBeforeTheHubDeleteAndNothingConfirmsEarly() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points + day2Points)
        await rig.hub.script(.fail(.unreachable))
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay2))
        #expect(ticket.localDeleted == 2)

        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(5)], "backing off")
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 2))

        rig.clock.advance(5)
        await rig.hub.script(.fail(.server(status: 500, code: "internal")))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(5), .ingest(3)], "the retry carries only the remaining points")
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 2))

        rig.clock.advance(10)
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.ingest(5), .ingest(3), .ingest(3)])
        // The first upload got no reply and may still land with day 2's points (#91): the delete waits until it cannot.
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 2))
        rig.clock.advance(PhoneStore.landingWindow)
        await rig.outbox.flush()
        #expect(await rig.hub.calls.last == .deleteDay(outboxDay2))
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 2, hubDeleted: 0))
        #expect(await rig.hub.stored.count == 3)
    }

    @Test func anUnreachableHubLeavesTheDeletionPending() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points)
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay1))
        await rig.hub.script(.fail(.unreachable), .fail(.unreachable))
        await rig.outbox.flush()
        rig.clock.advance(5)
        await rig.outbox.flush()

        #expect(await rig.hub.calls == [.ingest(3), .deleteDay(outboxDay1), .deleteDay(outboxDay1)])
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))
        #expect(try await deletions.pending() == [ticket])
        #expect(try await rig.outbox.status().pendingDeletions == 1)
        #expect(await rig.hub.stored.count == 3, "the hub still holds the day")

        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 3))
        #expect(await rig.hub.stored.isEmpty)
    }

    @Test func aHubErrorLeavesItPendingAndARefusalQuarantinesIt() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points)
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay1))
        var updates = deletions.updates(for: ticket.id).makeAsyncIterator()
        #expect(await updates.next() == .pending(localDeleted: 3))
        await rig.hub.script(
            .fail(.server(status: 500, code: "internal")),
            .fail(.malformedReply),
            .fail(.rejected(status: 400, code: "invalid_date", message: "bad day")))
        await rig.outbox.flush()
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3))
        rig.clock.advance(5)
        await rig.outbox.flush()
        #expect(try await deletions.state(of: ticket.id) == .pending(localDeleted: 3), "a malformed reply is no reply")
        rig.clock.advance(10)
        await rig.outbox.flush()

        let quarantined = DeletionState.quarantined(localDeleted: 3, errorCode: "invalid_date")
        #expect(try await deletions.state(of: ticket.id) == quarantined)
        #expect(try await deletions.pending().isEmpty)
        #expect(try await rig.outbox.status().quarantinedOperations == 1)
        #expect(await updates.next() == quarantined)
        #expect(await updates.next() == nil, "the stream finishes, never confirmed")
        #expect(try await rig.store.tombstones().map(\.target) == [.day(outboxDay1)], "the tombstone stays")
    }

    @Test func stateOfAnUnknownOrBatchOperationThrows() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points)
        let batch = try #require(try await rig.store.formBatch())
        let deletions = rig.coordinator()
        await #expect(throws: StoreError.operationNotAvailable(batch.id)) {
            try await deletions.state(of: DeletionID(rawValue: batch.id))
        }
        await #expect(throws: StoreError.operationNotAvailable(42)) { try await deletions.state(of: DeletionID(rawValue: 42)) }
    }

    /// R1-ALERTS: a day deleted with the hub unreachable reaches the hub as soon as the app is opened
    /// again, even when the open's flush arrives while the earlier attempt is still failing (it used to
    /// be swallowed, leaving the delete to a backoff timer that a suspended app never runs). Every step
    /// is logged.
    @Test func anOfflineDayDeleteIsSentByTheOpenThatArrivesDuringTheFailingAttempt() async throws {
        let log = TransferLog()
        let rig = try OutboxRig(diagnostics: log)
        try await rig.commit(day1Points)
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        let ticket = try await deletions.delete(.day(outboxDay1))

        await rig.hub.script(.fail(.unreachable))
        await rig.hub.hold()
        let offline = Task { await rig.outbox.flush() }
        await rig.hub.waitUntilHeld()
        let opened = Task { await rig.outbox.flush(trigger: .relaunch) }
        try await eventually("the open's flush joined the running one") { await rig.outbox.rerun }
        await rig.hub.release()
        await offline.value
        await opened.value

        #expect(await rig.hub.calls.suffix(2) == [.deleteDay(outboxDay1), .deleteDay(outboxDay1)])
        #expect(try await deletions.state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 3))
        #expect(log.names.contains("deletion_queued"))
        #expect(log.names.filter { $0 == "delete_sending" }.count == 2)
        #expect(log.names.contains("delete_failed"))
        #expect(log.names.contains("rerun_after_failure"))
        #expect(log.events.last { $0.fields["event"] == .string("acknowledged") }?.fields["hub_deleted"] == .int(3))
    }

    /// R1-ALERTS round 3: deleting a day again while its first delete waits for the hub (the screen
    /// reopened from the period pill) queues no second hub delete and no second tombstone.
    @Test func aSecondDeleteOfAPendingDayQueuesNothing() async throws {
        let rig = try OutboxRig()
        try await rig.commit(day1Points)
        await rig.outbox.flush()
        let deletions = rig.coordinator()
        let first = try await deletions.delete(.day(outboxDay1))
        let second = try await deletions.delete(.day(outboxDay1))
        #expect(second.id == first.id)
        #expect(try await deletions.pending().map(\.id) == [first.id])
        #expect(try await rig.store.tombstones().count == 1)
    }
    @Test func managedDeleteRecoversItsLostReplyAtTheOriginalBoundary() async throws {
        let rig = try OutboxRig()
        let first = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        await rig.hub.setRecovery(.managed(first))
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        let binding = try #require(try await rig.store.recoveryDelete(ticket.id.rawValue))
        #expect(binding.position == first)
        await rig.hub.script(.applyThenLose)
        await rig.outbox.flush()
        #expect(await rig.hub.deletionBindings.count == 1)
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 3, revision: 12)))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.deletionBindings.count == 1)
        #expect(try await coordinator.state(of: ticket.id) == .quarantined(
            localDeleted: 0, errorCode: "history_recovery_changed"))
    }

    @Test func aManagedDayDeleteReusesThePendingCutoffAndAllowsAFreshRequest() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 1, revision: 5)))
        let coordinator = rig.coordinator()
        let first = try await coordinator.delete(.day(outboxDay1))
        let repeated = try await coordinator.delete(.day(outboxDay1))
        #expect(repeated.id == first.id)
        await rig.outbox.flush()
        #expect(try await coordinator.state(of: first.id) == .confirmed(localDeleted: 0, hubDeleted: 0))
        let next = try await coordinator.delete(.day(outboxDay1))
        #expect(next.id != first.id)
        #expect(try await rig.store.recoveryDelete(next.id.rawValue)?.position.revision == 6)
    }

    @Test func managedDeleteWithoutReceiptAtANewerFrontierIsRetried() async throws {
        let rig = try OutboxRig()
        let first = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        await rig.hub.setRecovery(.managed(first))
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 2, revision: 11)))
        await rig.outbox.flush()
        #expect(await rig.hub.calls == [.deleteDay(outboxDay1)])
        #expect(try await coordinator.state(of: ticket.id) == .confirmed(localDeleted: 0, hubDeleted: 0))
        #expect(await rig.hub.deletionBindings.first?.position == first)
        #expect(try await rig.store.tombstones().count == 1)
    }

    @Test func aLaterPointFromAnotherDeviceSurvivesTheManagedDelete() async throws {
        let rig = try OutboxRig()
        let original = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        await rig.hub.setRecovery(.managed(original))
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        let other = outboxTrack(from: 20, count: 1)[0]
        await rig.hub.addLaterInput(other, operationID: "other-input", revision: 11)
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 2, revision: 11)))
        await rig.outbox.flush()
        #expect(try await coordinator.state(of: ticket.id) == .confirmed(localDeleted: 0, hubDeleted: 0))
        #expect(await rig.hub.stored.count == 1)
    }

    @Test func anOfflineManagedDeleteUsesItsSavedPosition() async throws {
        let rig = try OutboxRig()
        let position = HubRecoveryPosition(identity: "test-hub", generation: 2, revision: 10)
        await rig.hub.setRecovery(.managed(position))
        await rig.hub.setCachedAcceptance(position)
        await rig.hub.setRecoveryError(.unreachable, known: true)
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        await rig.outbox.flush()
        #expect(try await coordinator.state(of: ticket.id) == .pending(localDeleted: 0))
        #expect(try await rig.store.recoveryDelete(ticket.id.rawValue)?.position == position)
        await rig.hub.setRecovery(.managed(position))
        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await coordinator.state(of: ticket.id) == .confirmed(localDeleted: 0, hubDeleted: 0))
    }

    @Test func anIdentityChangeQuarantinesTheDelete() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(.init(identity: "first-hub", generation: 2, revision: 10)))
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        await rig.hub.setRecovery(.managed(.init(identity: "other-hub", generation: 2, revision: 11)))
        await rig.outbox.flush()
        #expect(try await coordinator.state(of: ticket.id) == .quarantined(
            localDeleted: 0, errorCode: "history_recovery_changed"))
    }

    @Test(arguments: [HubError.unauthorized, HubError.server(status: 502, code: nil)])
    func legacyDeletionStaysPendingOnStatusError(error: HubError) async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecoveryError(error)
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        #expect(try await coordinator.state(of: ticket.id) == .pending(localDeleted: 0))
        await rig.hub.setRecovery(.legacy, known: false)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(try await coordinator.state(of: ticket.id) == .confirmed(localDeleted: 0, hubDeleted: 0))
    }

    @Test func offlineLegacyDeletionWaitsForAConfirmedLegacyStatus() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecoveryError(.unreachable)
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        await rig.outbox.flush()
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await coordinator.state(of: ticket.id) == .pending(localDeleted: 0))
        await rig.hub.setRecovery(.legacy, known: false)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.calls == [.deleteDay(outboxDay1)])
        #expect(try await coordinator.state(of: ticket.id) == .confirmed(localDeleted: 0, hubDeleted: 0))
    }

    @Test func unboundOfflineDeleteIsHeldWhenTheHubProvesManaged() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecoveryError(.unreachable)
        let coordinator = rig.coordinator()
        let ticket = try await coordinator.delete(.day(outboxDay1))
        await rig.hub.setRecovery(.managed(.init(identity: "test-hub", generation: 1, revision: 1)))
        await rig.outbox.flush()
        #expect(await rig.hub.calls.isEmpty)
        #expect(try await coordinator.state(of: ticket.id) == .quarantined(
            localDeleted: 0, errorCode: "history_recovery_changed"))
        #expect(try await rig.store.tombstones().count == 1)
    }

}
