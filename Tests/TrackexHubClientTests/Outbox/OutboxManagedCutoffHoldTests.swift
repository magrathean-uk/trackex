import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexHubClient
@testable import TrackexStore

/// APP-09: a row an area delete holds back, older than the managed cutoff, shares a batch with a row the current
/// hub generation accepts. The eligible row is sent and acknowledged; the held row keeps its hold in an operation
/// of its own (pre-cutoff input is unproved for the current generation) and the eligible row is not quarantined.
@Suite struct OutboxManagedCutoffHoldTests {
    private let position = HubRecoveryPosition(identity: "synthetic-hub", generation: 1, revision: 4)

    @Test func anEligibleRowSendsAlongsideAHeldPreCutoffRow() async throws {
        let rig = try OutboxRig()
        await rig.hub.setRecovery(.managed(position))
        let cutoff = Date(timeIntervalSince1970: outboxNoon + 100)
        await rig.hub.setAcceptance(HubInputAcceptance(position: position, recordedAtOrAfter: cutoff))
        var held = outboxTrack(from: 0, count: 1)[0]
        held.timestamp = cutoff.addingTimeInterval(-60)
        var eligible = outboxTrack(from: 20, count: 1)[0]
        eligible.timestamp = cutoff.addingTimeInterval(60)
        eligible.latitude += 0.5
        try await rig.commit([held, eligible])
        let batch = try #require(try await rig.store.formBatch())
        // An area delete far from both points holds the older row behind it, as the purge plan leaves it.
        let far = ZoneCircle(centre: Coordinate(latitude: 60, longitude: 60), radiusMetres: 20)
        let ticket = try await rig.store.deleteLocally(.area(far))
        let heldMs = held.timestamp.storeMilliseconds
        try await rig.store.writer.write { db in
            try db.execute(sql: """
                INSERT INTO area_delete_hold (point_id, operation_id, removed_gap)
                SELECT p.id, ?, 0 FROM point p WHERE p.t_ms = ?
                """, arguments: [ticket.id.rawValue, heldMs])
        }

        await rig.outbox.flush()

        let uploads = await rig.hub.inputBindings
        #expect(uploads.count == 1)
        // Only the pre-cutoff row sits in a quarantined operation of its own; the eligible row is not in one.
        #expect(try await rig.store.outboxStatus().quarantinedPoints == 1)
        let pending = try await rig.store.pendingPoints()
        #expect(pending.map(\.timestamp.epochMilliseconds) == [held.timestamp.epochMilliseconds])
        let holds = try await rig.store.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM area_delete_hold") }
        #expect(holds == 1)
        _ = batch
    }
}
