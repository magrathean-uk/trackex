import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A handoff rechecks only the batch it hands off, through an index; the backlog sweep belongs to zone writes
/// (round 4 medium 2).
@Suite struct HandoffScopeTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: north(5000), longitude: baseLon), radiusMetres: 150)

    @Test func aHandoffLeavesAnotherBatchsCoveredFixToThatBatchsOwnHandoff() async throws {
        let store = try PhoneStore.inMemory()
        // Batch A holds a fix a zone write spared because a transport had A then; that transport has since finished.
        _ = try await store.pointSink.commit(
            [makePoint(0, metresNorth: 5000, source: .gpx)], origin: .gpx(routeID: "far"), endOfStream: true)
        let first = try #require(try await store.formBatch())
        try await store.markInFlight(first.id)
        _ = try store.withCurrentBatch(first.id) { $0 }
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        try await store.releaseHandoff(first.id)

        _ = try await store.pointSink.commit(track(from: 600, count: 3), origin: .phone, endOfStream: true)
        let second = try #require(try await store.formBatch())
        #expect(try store.withCurrentBatch(second.id) { $0.points }.count == 3)
        #expect(try await store.pendingPoints().count == 4, "batch A is not this handoff's to read")
        #expect(try store.withCurrentBatch(first.id) { $0.points }.isEmpty, "A's own handoff withdraws it")
    }

    @Test func theHandoffRecheckReadsOneBatchThroughItsIndex() async throws {
        let store = try PhoneStore.inMemory()
        let plan = try await store.writer.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + ZoneCoverage.batchCandidates, arguments: [1])
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("pending_upload_batch") }, "\(plan)")
        #expect(!plan.contains { $0.hasPrefix("SCAN") }, "\(plan)")
    }
}
