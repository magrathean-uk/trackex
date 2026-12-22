import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Stops the outbox as if the process died at each point of a batch's life, reopens the database
/// file with a new outbox, and checks that no point is lost and the resend is idempotent.
@Suite struct CrashSafetyTests {
    enum CrashPoint: String, CaseIterable, Sendable {
        /// The batch is formed and committed; nothing is in flight.
        case afterBatchFormation
        /// The batch is marked in flight; nothing was sent.
        case beforeSend
        /// The hub applied the batch; its reply never arrived.
        case betweenSendAndReply
        /// The hub replied ok; the store was not yet updated.
        case betweenReplyAndMarking

        /// True when the hub holds the crashed batch before the relaunch.
        var hubHasBatch: Bool { self == .betweenSendAndReply || self == .betweenReplyAndMarking }
    }

    /// 1500 points form two batches; the crash hits the second (500 points), after the first was confirmed.
    @Test(arguments: CrashPoint.allCases)
    func everyPointIsPendingOrConfirmedAfterACrashAndTheResendIsIdempotent(_ crash: CrashPoint) async throws {
        let database = try OutboxDatabase()
        let hub = ScriptedHub()
        let points = outboxTrack(from: 0, count: 1500)
        let allKeys = Set(points.map { HubKey($0) })
        let probe = CrashProbe(crash)

        do {
            let store = try database.open()
            let rig = try OutboxRig(store: store, hub: hub, fault: probe.hook)
            try await rig.commit(points)
            if crash == .betweenSendAndReply { await hub.script(.success, .applyThenLose) }
            await rig.outbox.flush()
            #expect(probe.fired, "the crash point was reached")
            #expect(await hub.ingestCalls == (crash.hubHasBatch ? 2 : 1))
        }

        // Relaunch: a new store over the same file, a new outbox.
        let store = try database.open()
        let pending = Set(try await store.pendingPoints().map { HubKey($0) })
        let confirmed = Set(await hub.stored.keys)
        #expect(pending.count == 500)
        #expect(pending.union(confirmed) == allKeys, "none lost")
        #expect(confirmed.count == (crash.hubHasBatch ? 1500 : 1000))
        let operation = try #require(try await store.operations().first)
        #expect(operation.state == (crash == .afterBatchFormation ? .queued : .inFlight))
        #expect(operation.pointCount == 500)

        let relaunched = try OutboxRig(store: store, hub: hub)
        await relaunched.outbox.flush(trigger: .relaunch)
        #expect(try await store.pendingPoints().isEmpty)
        #expect(try await store.operations().isEmpty)
        #expect(Set(await hub.stored.keys) == allKeys)
        #expect(await hub.stored.count == 1500, "the resend added nothing")
        #expect(await hub.repeatedFeatures == (crash.hubHasBatch ? 500 : 0))
        #expect(await hub.calls == (crash.hubHasBatch
            ? [.ingest(1000), .ingest(500), .ingest(500)] : [.ingest(1000), .ingest(500)]))
    }

    @Test func aCrashBeforeAHubDeleteReplyResendsTheDeleteAndItStaysPendingUntilThen() async throws {
        let database = try OutboxDatabase()
        let hub = ScriptedHub()
        let ticket: DeletionTicket
        do {
            let rig = try OutboxRig(store: database.open(), hub: hub) { step in
                if case .replied = step, await hub.calls.last == .deleteDay(outboxDay1) { throw SimulatedCrash() }
            }
            try await rig.commit(outboxTrack(from: 0, count: 3))
            await rig.outbox.flush()
            ticket = try await rig.coordinator().delete(.day(outboxDay1))
            await rig.outbox.flush()
            #expect(try await rig.coordinator().state(of: ticket.id) == .pending(localDeleted: 3))
        }
        let relaunched = try OutboxRig(store: database.open(), hub: hub)
        #expect(try await relaunched.coordinator().state(of: ticket.id) == .pending(localDeleted: 3))
        await relaunched.outbox.flush(trigger: .relaunch)
        #expect(await hub.calls == [.ingest(3), .deleteDay(outboxDay1), .deleteDay(outboxDay1)])
        // The first delete removed the points; the repeat finds none.
        #expect(try await relaunched.coordinator().state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 0))
    }

    /// The hub applies the delete but its reply never reaches the phone: the delete stays pending, goes again once the
    /// phone is sure the first cannot still land, and is then confirmed with the hub finding nothing left.
    @Test func aHubDeleteWhoseReplyNeverArrivesIsSentAgainAndStaysPendingUntilThen() async throws {
        let database = try OutboxDatabase()
        let hub = ScriptedHub()
        let ticket: DeletionTicket
        do {
            let rig = try OutboxRig(store: database.open(), hub: hub)
            try await rig.commit(outboxTrack(from: 0, count: 3))
            await rig.outbox.flush()
            await hub.script(.applyThenLose)
            ticket = try await rig.coordinator().delete(.day(outboxDay1))
            await rig.outbox.flush()
            #expect(await hub.stored.isEmpty, "the hub applied the delete")
            #expect(try await rig.coordinator().state(of: ticket.id) == .pending(localDeleted: 3), "no reply, so not confirmed")
        }
        let relaunched = try OutboxRig(store: database.open(), hub: hub)
        #expect(try await relaunched.coordinator().state(of: ticket.id) == .pending(localDeleted: 3))
        relaunched.clock.advance(PhoneStore.landingWindow)
        await relaunched.outbox.flush(trigger: .relaunch)
        #expect(await hub.calls == [.ingest(3), .deleteDay(outboxDay1), .deleteDay(outboxDay1)])
        #expect(try await relaunched.coordinator().state(of: ticket.id) == .confirmed(localDeleted: 3, hubDeleted: 0))
    }
}

/// Throws at the chosen point of the second batch, once. For `betweenSendAndReply` the scripted hub
/// loses the reply instead; the probe only records that the send was reached.
final class CrashProbe: Sendable {
    private let crash: CrashSafetyTests.CrashPoint
    private let state = Mutex<(batches: Int, fired: Bool)>((0, false))

    init(_ crash: CrashSafetyTests.CrashPoint) { self.crash = crash }

    var fired: Bool { state.withLock { $0.fired } }

    var hook: @Sendable (OutboxStep) async throws -> Void {
        { [self] step in
            let shouldFire = state.withLock { state -> Bool in
                if case .batchFormed = step { state.batches += 1 }
                guard state.batches == 2, !state.fired else { return false }
                let hit = switch (crash, step) {
                case (.afterBatchFormation, .batchFormed), (.beforeSend, .inFlight), (.betweenSendAndReply, .inFlight),
                     (.betweenReplyAndMarking, .replied):
                    true
                default:
                    false
                }
                if hit { state.fired = true }
                return hit && crash != .betweenSendAndReply
            }
            if shouldFire { throw SimulatedCrash() }
            if crash == .betweenSendAndReply, fired, case .replied = step {
                Issue.record("the reply was lost; the outbox must not see a reply")
            }
        }
    }
}
