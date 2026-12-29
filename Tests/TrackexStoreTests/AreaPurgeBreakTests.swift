import Foundation
import GRDB
import SQLite3
import Testing
import TrackexCore
@testable import TrackexStore

/// Area purges keep the route discontinuity they made, on the phone and for what it sends the hub
/// (#19 to #21, #26 to #28, #84). Synthetic points only.
@Suite struct AreaPurgeBreakTests {
    /// A point `metresEast` east of `makePoint`'s track.
    private func east(_ point: Point, _ metresEast: Double) -> Point {
        var p = point
        let metresPerDegree = Contract.earthRadiusMetres * cos(p.latitude * .pi / 180) * .pi / 180
        p.longitude += metresEast / metresPerDegree
        return p
    }

    private func circle(around metresNorth: Double, radius: Double = 20) -> ZoneCircle {
        ZoneCircle(centre: Coordinate(latitude: north(metresNorth), longitude: baseLon), radiusMetres: radius)
    }

    /// Stored points by timestamp: (break_before, has a pending-upload row).
    private func stored(_ store: PhoneStore) async throws -> [Int64: (breakBefore: Bool, pending: Bool)] {
        try await store.writer.read { db in
            var result: [Int64: (Bool, Bool)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT p.t_ms, p.break_before, u.point_id IS NOT NULL AS pending
                FROM point p LEFT JOIN pending_upload u ON u.point_id = p.id
                """) {
                result[row["t_ms"]] = (row["break_before"], row["pending"])
            }
            return result
        }
    }

    private func ms(_ p: Point) -> Int64 { p.timestamp.storeMilliseconds }

    /// A store whose clock is a day after the points, with an empty area purged around 150 m north.
    private func purged() async throws -> (PhoneStore, ZoneCircle) {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let area = circle(around: 150)
        let ticket = try await store.deleteLocally(.area(area))
        try await store.markInFlight(ticket.id.rawValue)
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
        return (store, area)
    }

    // MARK: #19, #20, #21

    @Test func purgeBreakADelayedBatchCrossingAPurgedAreaBreaksAfterTheDroppedFix() async throws {
        let (store, _) = try await purged()
        let route = [makePoint(0), makePoint(10, metresNorth: 150), makePoint(20, metresNorth: 300)]
        let receipt = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        let rows = try await stored(store)
        #expect(rows[ms(route[1])] == nil, "the interior fix is excluded")
        #expect(rows[ms(route[0])]?.breakBefore == false)
        #expect(rows[ms(route[2])]?.breakBefore == true, "the first fix after the gap starts a new segment")
    }

    @Test func purgeBreakIsKeptAcrossSeparateDelayedBatches() async throws {
        let (store, _) = try await purged()
        let route = [makePoint(0), makePoint(10, metresNorth: 150), makePoint(20, metresNorth: 300), makePoint(30, metresNorth: 315)]
        _ = try await store.pointSink.commit(Array(route[0...1]), origin: .phone, endOfStream: false)
        _ = try await store.pointSink.commit([route[2]], origin: .phone, endOfStream: false)
        _ = try await store.pointSink.commit([route[3]], origin: .phone, endOfStream: true)
        let rows = try await stored(store)
        #expect(rows[ms(route[1])] == nil)
        #expect(rows[ms(route[2])]?.breakBefore == true)
        #expect(rows[ms(route[3])]?.breakBefore == false)
    }

    @Test func purgeBreakOnASuccessorAlreadyOnTheHubSendsItAgainWithTheBreak() async throws {
        let (store, _) = try await purged()
        let later = makePoint(20, metresNorth: 300)
        _ = try await store.pointSink.commit([later], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.acknowledgeBatch(batch.id)
        #expect(try await stored(store)[ms(later)]?.pending == false)

        let delayed = [makePoint(0), makePoint(10, metresNorth: 150)]
        _ = try await store.pointSink.commit(delayed, origin: .phone, endOfStream: true)
        let rows = try await stored(store)
        #expect(rows[ms(later)]?.breakBefore == true)
        #expect(rows[ms(later)]?.pending == true, "queued again so the hub gets the break")
        let next = try #require(try await store.formBatch())
        #expect(try await store.batchPoints(next.id).first { $0.timestamp == later.timestamp }?.breakBefore == true)
    }

    // MARK: #26

    @Test func purgeBreakAnAreaPurgeMarksTheSurvivorOfAnUnbatchedRoute() async throws {
        let store = try PhoneStore.inMemory()
        let route = [makePoint(0), makePoint(10, metresNorth: 150), makePoint(20, metresNorth: 300)]
        _ = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)
        let ticket = try await store.deleteLocally(.area(circle(around: 150)))
        #expect(ticket.localDeleted == 1)
        let delete = try #require(try await store.operations().first)
        try await store.markInFlight(delete.id)
        try await store.acknowledgeDelete(delete.id, hubDeleted: 0)

        let batch = try #require(try await store.formBatch())
        let sent = try await store.batchPoints(batch.id)
        #expect(sent.map(\.timestamp) == [route[0].timestamp, route[2].timestamp])
        #expect(sent.map(\.breakBefore) == [false, true])
    }

    // MARK: #27, #84

    private struct HeldRoute {
        let store: PhoneStore
        let route: [Point]
        let area: ZoneCircle
    }

    /// P on the hub, Q quarantined, S on the hub; Q lies east, so only the Q-S chord crosses the circle returned.
    private func heldRoute(successorBreak: Bool, successorOnHub: Bool) async throws -> HeldRoute {
        let store = try PhoneStore.inMemory()
        var route = [makePoint(0), east(makePoint(10, metresNorth: 50), 40), makePoint(20, metresNorth: 100)]
        route[2].breakBefore = successorBreak
        _ = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)
        let first = try #require(try await store.formBatch(limit: 1))
        try await store.markInFlight(first.id)
        try await store.acknowledgeBatch(first.id)
        let second = try #require(try await store.formBatch(limit: 1))
        try await store.markInFlight(second.id)
        try await store.quarantine(second.id, errorCode: "invalid_body")
        if successorOnHub {
            let third = try #require(try await store.formBatch(limit: 1))
            try await store.markInFlight(third.id)
            try await store.acknowledgeBatch(third.id)
        }
        let centre = Coordinate(
            latitude: (route[1].latitude + route[2].latitude) / 2, longitude: (route[1].longitude + route[2].longitude) / 2)
        return HeldRoute(store: store, route: route, area: ZoneCircle(centre: centre, radiusMetres: 10))
    }

    private func runDelete(_ store: PhoneStore, _ area: ZoneCircle, accepted: Bool) async throws {
        let ticket = try await store.deleteLocally(.area(area))
        #expect(ticket.localDeleted == 0)
        try await store.markInFlight(ticket.id.rawValue)
        if accepted {
            try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
        } else {
            try await store.quarantine(ticket.id.rawValue, errorCode: "invalid_radius")
        }
    }

    @Test func purgeBreakARefusedPurgeDoesNotMaskALaterAcceptedOneOverTheSameEdge() async throws {
        let held = try await heldRoute(successorBreak: false, successorOnHub: true)
        let (store, area) = (held.store, held.area)
        try await runDelete(store, area, accepted: false)
        try await runDelete(store, area, accepted: true)
        #expect(try await store.requeueQuarantined() == 0, "the held point stays out of every outgoing batch")
        let status = try await store.outboxStatus()
        #expect(status.quarantinedPoints == 1)
        #expect(status.quarantineReasons.contains(PhoneStore.deletedAreaCode))
    }

    @Test func purgeBreakASuccessorWhoseBreakReachedTheHubReleasesTheHeldPredecessor() async throws {
        let held = try await heldRoute(successorBreak: true, successorOnHub: true)
        let (store, route, area) = (held.store, held.route, held.area)
        try await runDelete(store, area, accepted: true)
        #expect(try await store.requeueQuarantined() == 1, "the predecessor is sent again")
        let batch = try #require(try await store.operations().first { $0.state == .queued })
        #expect(try await store.batchPoints(batch.id).map(\.timestamp) == [route[1].timestamp])
        let rows = try await stored(store)
        #expect(rows[ms(route[2])]?.breakBefore == true && rows[ms(route[2])]?.pending == false, "the route stays split")
    }

    @Test func purgeBreakASuccessorWithOnlyALocalBreakKeepsTheHold() async throws {
        let held = try await heldRoute(successorBreak: true, successorOnHub: false)
        let (store, area) = (held.store, held.area)
        try await runDelete(store, area, accepted: true)
        #expect(try await store.requeueQuarantined() == 0)
        #expect(try await store.outboxStatus().quarantineReasons == [PhoneStore.deletedAreaCode])
    }

    @Test func purgeBreakASuccessorOnTheHubWithoutABreakKeepsTheHold() async throws {
        let held = try await heldRoute(successorBreak: false, successorOnHub: true)
        let (store, area) = (held.store, held.area)
        try await runDelete(store, area, accepted: true)
        #expect(try await store.requeueQuarantined() == 0)
    }

    /// Review sequence (#84): the successor goes out unbroken in flight, a purge that is then refused marks it only
    /// locally, its upload is acknowledged, and a second purge is accepted while the predecessor stays quarantined.
    @Test func purgeBreakALocalBreakFromARefusedPurgeOnAnInFlightSuccessorIsNoHubProof() async throws {
        let held = try await heldRoute(successorBreak: false, successorOnHub: false)
        let (store, route, area) = (held.store, held.route, held.area)
        let upload = try #require(try await store.formBatch(limit: 1))
        try await store.markInFlight(upload.id)
        let refused = try await store.deleteLocally(.area(area))
        try await store.acknowledgeBatch(upload.id)
        try await store.markInFlight(refused.id.rawValue)
        try await store.quarantine(refused.id.rawValue, errorCode: "invalid_radius")
        #expect(try await stored(store)[ms(route[2])]?.breakBefore == true)
        try await runDelete(store, area, accepted: true)

        #expect(try await store.requeueQuarantined() == 0, "the predecessor stays held: the hub never got the break")
        #expect(try await store.outboxStatus().quarantineReasons.contains(PhoneStore.deletedAreaCode))
        let next = try #require(try await store.formBatch())
        #expect(try await store.batchPoints(next.id).map(\.timestamp) == [route[2].timestamp], "the break goes out")
        #expect(try await store.batchPoints(next.id).first?.breakBefore == true)
    }

    /// Review sequence (blocker): the predecessor's upload is paused before its body is built, a purge across the
    /// edge to a successor already on the hub holds it back, then a late fix just before it is dropped by that purge.
    @Test func purgeBreakAHeldInFlightPredecessorGoesAheadOfItsPurgeAndIsNeverBatchedBehindIt() async throws {
        let syncedAt = Date(timeIntervalSince1970: noonDay1 + 86_400)
        let clock = TestClock(syncedAt)
        let store = try PhoneStore.inMemory(clock: clock.function)
        let route = [makePoint(0), east(makePoint(10, metresNorth: 50), 40), makePoint(20, metresNorth: 100)]
        let centre = Coordinate(
            latitude: (route[1].latitude + route[2].latitude) / 2, longitude: (route[1].longitude + route[2].longitude) / 2)
        let area = ZoneCircle(centre: centre, radiusMetres: 10)
        _ = try await store.pointSink.commit([route[0], route[2]], origin: .phone, endOfStream: true)
        let synced = try #require(try await store.formBatch())
        try await store.markInFlight(synced.id)
        try await store.acknowledgeBatch(synced.id)
        _ = try await store.pointSink.commit([route[1]], origin: .phone, endOfStream: true)
        let paused = try #require(try await store.formBatch())
        try await store.markInFlight(paused.id)

        let ticket = try await store.deleteLocally(.area(area))
        var late = makePoint(5)
        late.latitude = centre.latitude
        late.longitude = centre.longitude
        let receipt = try await store.pointSink.commit([late], origin: .phone, endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        #expect(try await stored(store)[ms(route[1])]?.breakBefore == true)

        #expect(try await store.formBatch() == nil, "a held point is never batched behind its purge")
        #expect(try await store.batchPoints(paused.id).isEmpty, "the paused body goes out without it")
        // Nothing is sent, so the outbox acknowledges it locally: that is no upload and leaves the last upload time.
        clock.set(syncedAt.addingTimeInterval(10))
        try await store.acknowledgeEmptyBatch(paused.id)
        #expect(try await store.outboxStatus().lastUploadAt == syncedAt)
        // A stale claim of the retired batch, or its late reply, changes nothing.
        await #expect(throws: StoreError.operationNotAvailable(paused.id)) {
            try await store.markInFlight(paused.id)
        }
        await #expect(throws: StoreError.operationNotAvailable(paused.id)) {
            try await store.acknowledgeBatch(paused.id)
        }
        #expect(try await store.outboxStatus().lastUploadAt == syncedAt)
        let order = try await store.operations()
        let resend = try #require(order.first)
        #expect(resend.id != ticket.id.rawValue, "the predecessor goes again before the purge")
        #expect(try await store.batchPoints(resend.id).map(\.timestamp) == [route[1].timestamp])
        await #expect(throws: StoreError.operationNotAvailable(ticket.id.rawValue)) {
            try await store.markInFlight(ticket.id.rawValue)
        }
        try await store.markInFlight(resend.id)
        // It still holds the predecessor, so the empty path may not retire it.
        await #expect(throws: StoreError.operationNotAvailable(resend.id)) {
            try await store.acknowledgeEmptyBatch(resend.id)
        }
        try await store.acknowledgeBatch(resend.id)
        #expect(try await store.outboxStatus().lastUploadAt == clock.now)
        try await store.markInFlight(ticket.id.rawValue)
    }

    // MARK: #28

    @Test func purgeBreakAStaleClaimOfADeleteLosesToABatchSentAgainAheadOfIt() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([makePoint(0)], origin: .phone, endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.quarantine(batch.id, errorCode: "invalid_body")
        _ = try await store.deleteLocally(.area(circle(around: 5000)))
        let selected = try #require(try await store.operations().first { $0.state != .quarantined })
        #expect(selected.kind != .batch)

        #expect(try await store.requeueQuarantined() == 1)
        await #expect(throws: StoreError.operationNotAvailable(selected.id)) {
            try await store.markInFlight(selected.id)
        }
        let head = try #require(try await store.operations().first { $0.state != .quarantined })
        #expect(head.kind == .batch)
        try await store.markInFlight(head.id)
        try await store.acknowledgeBatch(head.id)
        try await store.markInFlight(selected.id)
    }
}

// Keep database work bounded as the upload queue grows.
extension AreaPurgeBreakTests {
    @Test func purgePlanningSkipsUnrelatedUnbatchedRows() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/history/valid/overland-batch--zone-day.json")
        let samples = try OverlandCodec.decodePoints(Data(contentsOf: fixture)).filter { $0.source == .phone }
        let sample = try #require(samples.first)
        let centre = try #require(samples.dropFirst().first)
        let circle = ZoneCircle(centre: centre.coordinate, radiusMetres: 20)
        let store = try PhoneStore.inMemory()
        let emptyWork = try await purgePlanningSteps(store, circle: circle)
        let points = (0..<512).map { index in
            var point = sample
            point.timestamp = sample.timestamp.addingTimeInterval(Double(index))
            return point
        }
        let receipt = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        try #require(receipt.stored == points.count)
        let backlogWork = try await purgePlanningSteps(store, circle: circle)
        #expect(backlogWork <= emptyWork + 2)
    }

    @Test func aZoneSaveSkipsWaitingUploadsFarFromIt() async throws {
        let store = try PhoneStore.inMemory()
        let zone = circle(around: 0)
        let emptyWork = try await withdrawalSteps(store, circle: zone)
        let points = (0..<512).map { makePoint(Double($0), metresNorth: 5000) }
        let receipt = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        try #require(receipt.stored == points.count)
        let backlogWork = try await withdrawalSteps(store, circle: zone)
        #expect(backlogWork <= emptyWork + 16)
    }

    @Test func aLongHeldSuffixCostsLinearDatabaseWork() async throws {
        let area = circle(around: 150)
        func work(_ count: Int) async throws -> Int {
            let store = try PhoneStore.inMemory()
            let endpoint = makePoint(600, metresNorth: 300)
            _ = try await store.pointSink.commit([endpoint], origin: .phone, endOfStream: true)
            let batch = try #require(try await store.formBatch())
            try await store.markInFlight(batch.id)
            try await store.acknowledgeBatch(batch.id)
            let points = (0..<count).map { makePoint(Double($0)) }
            _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
            _ = try #require(try await store.formBatch())
            return try await purgePlanningSteps(store, circle: area, expectedHolds: count)
        }
        let small = try await work(24)
        let large = try await work(96)
        #expect(large <= small * 5)
    }
}

private func withdrawalSteps(_ store: PhoneStore, circle: ZoneCircle) async throws -> Int {
    try await store.writer.write { db in
        var steps = 0
        try withUnsafeMutablePointer(to: &steps) { count in
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, count)
            defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            try ZoneCoverage.withdrawUploads(inside: [circle], db)
        }
        return steps
    }
}

private func purgePlanningSteps(_ store: PhoneStore, circle: ZoneCircle, expectedHolds: Int = 0) async throws -> Int {
    try await store.writer.read { db in
        var steps = 0
        try withUnsafeMutablePointer(to: &steps) { count in
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, count)
            defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            var plan = AreaDeleteHolds(circle: circle, removed: [])
            try plan.run(db)
            #expect(plan.held.count == expectedHolds)
        }
        return steps
    }
}
