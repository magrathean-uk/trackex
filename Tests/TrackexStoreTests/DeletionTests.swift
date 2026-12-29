import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct DeletionTests {
    /// Day 1: three points (one a marker) in a queued batch and two unbatched; day 2: two points.
    private func seeded(clock: TestClock) async throws -> PhoneStore {
        let store = try PhoneStore.inMemory(clock: clock.function)
        var first = track(from: 0, count: 3)
        first[1].event = .arrived
        _ = try await store.pointSink.commit(first, origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(track(from: 86_400, count: 2, startMetres: 2000), origin: .phone, endOfStream: true)
        _ = try await store.formBatch(limit: 3)
        _ = try await store.pointSink.commit(track(from: 100, count: 2, startMetres: 45), origin: .phone, endOfStream: true)
        return store
    }

    @Test func deletingADayRemovesPointsMarkersRowsAndEmptyUnsentBatchesAndRecordsATombstone() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 3 * 86_400))
        let store = try await seeded(clock: clock)
        #expect(try store.rowCount("marker") == 1)
        let ticket = try await store.deleteLocally(.day(day1))
        #expect(ticket.localDeleted == 5)
        #expect(ticket.target == .day(day1))
        let remaining = try await store.pendingPoints()
        #expect(remaining.count == 2)
        #expect(remaining.allSatisfy { $0.day == day2 })
        #expect(try store.rowCount("marker") == 0)
        #expect(try store.rowCount("pending_upload") == 2)

        let ops = try await store.operations()
        #expect(ops.count == 1)
        #expect(ops[0].kind == .delete(.day(day1)))
        #expect(ops[0].id == ticket.id.rawValue)
        #expect(ops[0].localDeleted == 5)
        let tombstones = try await store.tombstones()
        #expect(tombstones.count == 1)
        #expect(tombstones[0].target == .day(day1))
        #expect(tombstones[0].deletedAt == clock.now)
    }

    @Test func deletingADayKeepsAPartlyMatchingUnsentBatchWithItsOtherRows() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        _ = try await store.pointSink.commit(track(from: 86_400, count: 2, startMetres: 2000), origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        #expect(batch.pointCount == 4)
        _ = try await store.deleteLocally(.day(day1))
        let ops = try await store.operations()
        #expect(ops.map(\.id).first == batch.id)
        #expect(ops.first?.pointCount == 2)
        #expect(try await store.batchPoints(batch.id).allSatisfy { $0.day == day2 })
    }

    @Test func deletingAnAreaRemovesOnlyPointsInsideAndQueuesBehindABatchInFlight() async throws {
        let store = try PhoneStore.inMemory()
        // 0 m to 300 m north; the circle covers 100 m to 200 m.
        var points = track(from: 0, count: 21)
        points[10].event = .arrived
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let inFlight = try #require(try await store.formBatch(limit: 5))
        try await store.markInFlight(inFlight.id)
        let circle = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 50)
        let inside = points.filter { ZoneSet(circles: [circle]).contains($0) }
        #expect(!inside.isEmpty)

        let ticket = try await store.deleteLocally(.area(circle))
        #expect(ticket.localDeleted == inside.count)
        let remaining = try await store.pendingPoints()
        #expect(remaining.count == points.count - inside.count)
        #expect(remaining.allSatisfy { !ZoneSet(circles: [circle]).contains($0) })
        #expect(try store.rowCount("marker") == 0)

        let ops = try await store.operations()
        #expect(ops.map(\.id) == [inFlight.id, ticket.id.rawValue])
        #expect(ops[0].state == .inFlight)
        #expect(ops[0].pointCount == 5)
        #expect(ops[1].kind == .delete(.area(circle)))
        #expect(try await store.tombstones().map(\.target) == [.area(circle)])
    }

    @Test func aPointOlderThanADayTombstoneArrivingLaterIsDroppedAndANewerOneKept() async throws {
        // Deleted at 12:00 on day 1; the watch later delivers 11:00 and 13:00 of the same day.
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1))
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.commit(track(from: -7200, count: 2), origin: .phone, endOfStream: true)
        _ = try await store.deleteLocally(.day(day1))
        #expect(try store.rowCount("point") == 0)

        let older = makePoint(-3600, source: .watch)
        var newer = makePoint(3600, metresNorth: 30, source: .watch)
        newer.uploadDeviceID = watchInstall.uuidString
        let receipt = try await store.pointSink.commit([older, newer], origin: watchOrigin(1), endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        #expect(receipt.stored == 1)
        #expect(receipt.ackedSeq == 1)
        #expect(try await store.pendingPoints() == [newer])
        // Another day is untouched by the tombstone.
        let otherDay = makePoint(-86_400, source: .health)
        #expect(try await store.pointSink.commit([otherDay], origin: .health(routeID: "r"), endOfStream: true).stored == 1)
    }

    @Test func aPointOlderThanAnAreaTombstoneInsideItIsDropped() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let circle = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 100)
        _ = try await store.deleteLocally(.area(circle))
        let olderInside = makePoint(-600, metresNorth: 0, source: .gpx)
        let olderOutside = makePoint(-300, metresNorth: 500, source: .gpx)
        let newerInside = makePoint(600, metresNorth: 10, source: .gpx)
        let receipt = try await store.pointSink.commit(
            [olderInside, olderOutside, newerInside], origin: .gpx(routeID: "file"), endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        #expect(try await store.pendingPoints() == [olderOutside, newerInside])
    }

    @Test func anAreaRadiusOutOfRangeIsRefusedAndChangesNothing() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        for radius in [9.9, 5000.1, .nan] {
            await #expect(throws: StoreError.self) {
                let centre = Coordinate(latitude: baseLat, longitude: baseLon)
                return try await store.deleteLocally(.area(ZoneCircle(centre: centre, radiusMetres: radius)))
            }
        }
        #expect(try store.rowCount("point") == 2)
        #expect(try store.rowCount("tombstone") == 0)
        #expect(try store.rowCount("outbox_operation") == 0)
    }

    @Test func aPolarPurgeIncludesTheFullLongitudeRange() async throws {
        let store = try PhoneStore.inMemory()
        let centre = Coordinate(latitude: 90, longitude: -180)
        let circle = ZoneCircle(centre: centre, radiusMetres: 100)
        var inside = makePoint(0)
        inside.latitude = centre.latitude
        inside.longitude = 180
        var outside = makePoint(10)
        outside.latitude = centre.latitude - 1
        outside.longitude = inside.longitude
        let receipt = try await store.pointSink.commit([inside, outside], origin: .phone, endOfStream: true)
        try #require(receipt.stored == 2)

        let ticket = try await store.deleteLocally(.area(circle))
        #expect(ticket.localDeleted == 1)
        #expect(try await store.pendingPoints().map(\.timestamp) == [outside.timestamp])
        #expect(try store.rowCount("point") == 1)
    }

    @Test func tombstonesArePermanentAcrossReopening() async throws {
        let db = try TempDatabase()
        let clock = TestClock()
        do {
            let store = try db.open(clock: clock)
            _ = try await store.deleteLocally(.day(day1))
        }
        let store = try db.open(clock: clock)
        let receipt = try await store.pointSink.commit([makePoint(-60)], origin: .phone, endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        #expect(try await store.tombstones().count == 1)
    }

    /// A day the hub confirmed can fill again there (another phone, a restored copy), so deleting it once more with
    /// no local points left asks the hub again.
    @Test func deletingAnAcknowledgedDeletedDayAgainAsksTheHubAgain() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        let first = try await store.deleteLocally(.day(day1))
        try await store.markInFlight(first.id.rawValue)
        try await store.acknowledgeDelete(first.id.rawValue, hubDeleted: 2)
        let second = try await store.deleteLocally(.day(day1))
        #expect(second.id != first.id)
        #expect(second.localDeleted == 0)
        #expect(try await store.operations().map(\.id) == [second.id.rawValue])
        #expect(try await store.operation(second.id.rawValue)?.state == .queued)
    }

    /// A Watch-only walk between two deletes of the same day, handed over after the second, is dropped.
    @Test(arguments: [false, true])
    func aRepeatedDayDeleteCoversPointsRecordedSinceTheFirst(acknowledged: Bool) async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let first = try await store.deleteLocally(.day(day1))
        if acknowledged {
            try await store.markInFlight(first.id.rawValue)
            try await store.acknowledgeDelete(first.id.rawValue, hubDeleted: 0)
        }
        let revision = try store.rulesRevisionNow()
        clock.set(clock.now.addingTimeInterval(7200))
        let second = try await store.deleteLocally(.day(day1))
        #expect((second.id == first.id) == !acknowledged)
        #expect(try store.rowCount("tombstone") == (acknowledged ? 2 : 1))
        #expect(try store.rulesRevisionNow() > revision)

        let receipt = try await store.pointSink.commit(
            [makePoint(3600, source: .watch)], origin: watchOrigin(1), endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        #expect(try store.rowCount("point") == 0)
    }

    /// A request handed off may carry its cutoff already, so its acknowledgement cannot confirm a later one.
    @Test(arguments: [false, true])
    func aDayDeleteRepeatedWhileInFlightIsQueuedBehindIt(managed: Bool) async throws {
        let database = try TempDatabase()
        let clock = TestClock()
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        func delete(_ store: PhoneStore) async throws -> DeletionTicket {
            let binding = managed ? HubRecoveryMutation(position: position, operationID: UUID().uuidString) : nil
            return try await store.deleteLocally(.day(day1), recovery: binding)
        }
        let first: Int64
        let handedOff: Date
        do {
            let store = try database.open(clock: clock)
            _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
            first = try await delete(store).id.rawValue
            clock.set(clock.now.addingTimeInterval(60))
            #expect(try await delete(store).id.rawValue == first, "a queued request is still reused")
            handedOff = clock.now
            try await store.markInFlight(first)
        }

        let store = try database.open(clock: clock)
        clock.set(clock.now.addingTimeInterval(60))
        let second = try await delete(store).id.rawValue
        #expect(second != first)
        #expect(try await delete(store).id.rawValue == second)
        #expect(try await store.resendCutoff(of: first) == handedOff)
        #expect(try await store.resendCutoff(of: second) == clock.now)

        try await store.acknowledgeDelete(first, hubDeleted: 0)
        #expect(try await store.pendingDeletes().map(\.id) == [second])
        #expect(try await store.historyTombstones().map { $0.confirmedAt != nil } == [true, false])
    }

    /// A delete sent again after a hub restore keeps the first cutoff, so a new request is never folded into it.
    @Test func aDayDeletedWhileItsResendWaitsIsQueuedOnItsOwn() async throws {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let first = try await store.deleteLocally(.day(day1))
        try await store.markInFlight(first.id.rawValue)
        try await store.acknowledgeDelete(first.id.rawValue, hubDeleted: 0)
        _ = try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 1), requestedAt: clock.now)
        clock.set(clock.now.addingTimeInterval(3600))
        #expect(try await store.observeHubStore(HubStoreMark(instance: "aa", deletions: 0), requestedAt: clock.now))

        let again = try await store.deleteLocally(.day(day1))
        #expect(try await store.pendingDeletes().count == 2)
        #expect(try await store.resendCutoff(of: again.id.rawValue) == clock.now, "the new request has its own, later cutoff")
    }

    /// A refused delete the owner repeats successfully no longer counts as unconfirmed or held back.
    @Test func anAcknowledgedDayDeleteSettlesAnEarlierRefusedOne() async throws {
        let store = try PhoneStore.inMemory()
        let refused = try await store.deleteLocally(.day(day1))
        try await store.quarantine(refused.id.rawValue, errorCode: "history_unavailable")
        let other = try await store.deleteLocally(.day(day2))
        try await store.quarantine(other.id.rawValue, errorCode: "history_unavailable")
        for day in [day1, day2] {
            #expect(try await store.routeTileDeletionState().hasUnconfirmed)
            let repeated = try await store.deleteLocally(.day(day))
            try await store.markInFlight(repeated.id.rawValue)
            try await store.acknowledgeDelete(repeated.id.rawValue, hubDeleted: 0)
            #expect(try await store.outboxStatus().quarantinedOperations == (day == day1 ? 1 : 0))
        }
        #expect(try await store.routeTileDeletionState().hasUnconfirmed == false)
        #expect(try await store.historyTombstones().allSatisfy { $0.confirmedAt != nil })
    }

    /// The points of an area go in a few statements, not one each: recording waits for the transaction.
    @Test func deletingAnAreaTakesFewStatements() async throws {
        let store = try PhoneStore.inMemory()
        let points = (0..<600).map { makePoint(Double($0)) }
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let deletes = StatementCounter(prefix: "DELETE FROM point ")
        try await store.writer.write { db in db.trace { deletes.record("\($0)") } }
        let area = ZoneCircle(centre: Coordinate(latitude: baseLat, longitude: baseLon), radiusMetres: 20)
        #expect(try await store.deleteLocally(.area(area)).localDeleted == 600)
        #expect(try store.rowCount("point") == 0)
        #expect((1...3).contains(deletes.count))
    }
}

/// Counts the different SQL statements that start with `prefix`. A statement is traced again for each trigger it fires.
private final class StatementCounter: Sendable {
    private let prefix: String
    private let seen = Mutex(Set<String>())

    init(prefix: String) { self.prefix = prefix }

    var count: Int { seen.withLock { $0.count } }

    func record(_ sql: String) {
        if sql.hasPrefix(prefix) { seen.withLock { _ = $0.insert(sql) } }
    }
}
