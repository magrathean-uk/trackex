import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct PointSinkTests {
    @Test func phoneCommitStoresPointsWithOnePendingRowEachAndMarkers() async throws {
        let store = try PhoneStore.inMemory()
        var points = track(from: 0, count: 4)
        points[1].event = .arrived
        points[2].event = .left
        let receipt = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        #expect(receipt == PointSinkReceipt(stored: 4, insertedPhoneFix: points[3]))
        #expect(try await store.pendingPoints() == points)
        #expect(try store.rowCount("pending_upload") == 4)
        #expect(try store.rowCount("marker") == 2)
    }

    @Test func lastPointIsHeldUntilTheNextCommitAndSurvivesReopening() async throws {
        let db = try TempDatabase()
        let points = track(from: 0, count: 3)
        do {
            let store = try db.open()
            let first = try await store.pointSink.commit(Array(points[0..<2]), origin: .phone, endOfStream: false)
            #expect(first.stored == 1)
            #expect(try store.filterStateBytes(.phone) != nil)
        }
        let store = try db.open()
        let second = try await store.pointSink.commit([points[2]], origin: .phone, endOfStream: true)
        #expect(second.stored == 2)
        #expect(try await store.pendingPoints() == points)
        #expect(try store.filterStateBytes(.phone) == nil)
    }

    @Test func zonesDropInsidePointsAndBreakTheRouteAtTheRim() async throws {
        let store = try PhoneStore.inMemory()
        let zone = ZoneCircle(centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        // 0 m to 600 m in 15 m steps: the points within 50 m of the 300 m mark lie inside.
        let points = track(from: 0, count: 41)
        let inside = points.filter { ZoneSet(circles: [zone]).contains($0) }.count
        #expect(inside > 0)
        let receipt = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        #expect(receipt.droppedInZone == inside)
        let stored = try await store.pendingPoints()
        #expect(stored.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(stored.filter(\.synthetic).count == 2)
        #expect(stored.contains { $0.synthetic && $0.breakBefore })
        #expect(receipt.stored == stored.count)
    }

    /// N22: the receipt names the newest real phone fix the transaction inserted, never an excluded input.
    @Test func theReceiptNamesTheInsertedFixNotTheLatestInput() async throws {
        let store = try PhoneStore.inMemory()
        let zone = ZoneCircle(centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let outside = makePoint(0, metresNorth: 200)
        let held = try await store.pointSink.commit([outside], origin: .phone, endOfStream: false)
        #expect(held.stored == 0 && held.insertedPhoneFix == nil, "the last point is held: nothing inserted")
        // The next input lies inside: it is excluded, the held fix and the rim point are inserted.
        let released = try await store.pointSink.commit([makePoint(10, metresNorth: 300)], origin: .phone, endOfStream: false)
        #expect(released.stored == 2)
        #expect(released.insertedPhoneFix?.timestamp == outside.timestamp, "the held fix, not the newer excluded input")
        // Still inside, then out: only the re-entry rim point (synthetic) and a held fix follow.
        let rimOnly = try await store.pointSink.commit([makePoint(20, metresNorth: 310)], origin: .phone, endOfStream: false)
        #expect(rimOnly.insertedPhoneFix == nil)
        let exit = try await store.pointSink.commit([makePoint(30, metresNorth: 450)], origin: .phone, endOfStream: false)
        #expect(exit.insertedPhoneFix == nil, "a rim point alone is no fix; the outside fix is held")
        let watch = try await store.pointSink.commit(
            track(from: 100, count: 3, source: .watch), origin: .watch(WatchBatchKey(installID: UUID(), seq: 1)), endOfStream: true)
        #expect(watch.insertedPhoneFix == nil, "only phone commits report a fix")
    }

    @Test func repeatedIdempotencyKeysAreDuplicates() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 3)
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let again = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        #expect(again.stored == 0)
        #expect(again.duplicates == 3)
        // The same instant from another source is a different key.
        let watch = try await store.pointSink.commit(
            track(from: 0, count: 3, source: .watch), origin: .health(routeID: "r"), endOfStream: true)
        #expect(watch.stored == 3)
        #expect(try store.rowCount("point") == 6)
    }

    @Test func watchAckIsContiguousAcrossGapsAndRepeatsAreNoOps() async throws {
        let store = try PhoneStore.inMemory()
        let sink = store.pointSink
        let one = try await sink.commit(track(from: 0, count: 3, source: .watch), origin: watchOrigin(1), endOfStream: false)
        #expect(one.ackedSeq == 1)
        #expect(!one.repeatedBatch)
        let pointsBeforeGap = try store.rowCount("point")
        let three = try await sink.commit(track(from: 100, count: 3, source: .watch), origin: watchOrigin(3), endOfStream: false)
        #expect(three == PointSinkReceipt(ackedSeq: 1))
        #expect(try store.rowCount("point") == pointsBeforeGap)
        #expect(try store.rowCount("watch_held") == 1)
        let two = try await sink.commit(track(from: 50, count: 3, source: .watch), origin: watchOrigin(2), endOfStream: false)
        #expect(two.ackedSeq == 3)
        #expect(two.stored == 6)
        #expect(try store.rowCount("watch_batch") == 0)
        #expect(try store.rowCount("watch_held") == 0)

        let rowsBefore = try store.rowCount("point")
        let pendingBefore = try store.rowCount("pending_upload")
        let stateBefore = try store.filterStateBytes(watchOrigin(1))
        for seq in [1, 2, 3] {
            let repeated = try await sink.commit(track(from: 900, count: 3, source: .watch), origin: watchOrigin(seq), endOfStream: true)
            #expect(repeated == PointSinkReceipt(ackedSeq: 3, repeatedBatch: true))
        }
        #expect(try store.rowCount("point") == rowsBefore)
        #expect(try store.rowCount("pending_upload") == pendingBefore)
        #expect(try store.filterStateBytes(watchOrigin(1)) == stateBefore)
        #expect(try await sink.ackedSeq(installID: watchInstall) == 3)
        #expect(try await sink.ackedSeq(installID: UUID()) == 0)
    }

    @Test func aHeldBatchAboveAGapIsARepeat() async throws {
        let store = try PhoneStore.inMemory()
        let first = try await store.pointSink.commit(track(from: 0, count: 2, source: .watch), origin: watchOrigin(2), endOfStream: false)
        #expect(first == PointSinkReceipt(ackedSeq: 0))
        let again = try await store.pointSink.commit(track(from: 0, count: 2, source: .watch), origin: watchOrigin(2), endOfStream: false)
        #expect(again == PointSinkReceipt(ackedSeq: 0, repeatedBatch: true))
        #expect(try store.rowCount("watch_held") == 1)
        #expect(try store.rowCount("point") == 0)
    }

    /// Batches 3 and 2 before 1 through a zone give the outside fixes of 1, 2, 3 in order, with the crossing
    /// broken: the held batches reach `ZoneFilter` in sequence order. A held batch loses its interior fixes before
    /// it is held (round 2 review), so a crossing inside it is a break without rim points.
    @Test(arguments: [[1, 2, 3], [3, 2, 1], [2, 3, 1], [3, 1, 2]])
    func arrivalOrderDoesNotChangeTheFilteredStream(order: [Int]) async throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50)
        // 0 m to 600 m in 15 m steps, split so that batch 2 crosses the zone.
        let points = track(from: 0, count: 41, source: .watch)
        let batches = [Array(points[0..<15]), Array(points[15..<27]), Array(points[27...])]

        func run(_ order: [Int]) async throws -> (stored: [Point], acks: [Int?]) {
            let store = try PhoneStore.inMemory()
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
            var acks: [Int?] = []
            for seq in order {
                acks.append(try await store.pointSink.commit(batches[seq - 1], origin: watchOrigin(seq), endOfStream: false).ackedSeq)
            }
            return (try await store.pendingPoints(), acks)
        }

        let inOrder = try await run([1, 2, 3])
        let arrived = try await run(order)
        func fixes(_ points: [Point]) -> [Point] {
            points.filter { !$0.synthetic }.map { var p = $0; p.breakBefore = false; p.keep = false; return p }
        }
        let set = ZoneSet(circles: [zone])
        #expect(fixes(arrived.stored) == fixes(inOrder.stored))
        #expect(arrived.stored.allSatisfy { !set.contains($0) })
        #expect(arrived.stored.filter(\.synthetic).count <= 2)
        #expect(arrived.stored.filter(\.breakBefore).count == 1)
        #expect(arrived.acks.last == 3)
        // `acked_seq` never passes a gap.
        for (index, ack) in arrived.acks.enumerated() {
            let seen = Set(order[...index])
            var contiguous = 0
            while seen.contains(contiguous + 1) { contiguous += 1 }
            #expect(ack == contiguous)
        }
    }

    @Test func aHeldBatchIsFilteredAgainstTombstonesWhenTheGapCloses() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 3600))
        let store = try PhoneStore.inMemory(clock: clock.function)
        _ = try await store.pointSink.commit(track(from: 200, count: 2, source: .watch), origin: watchOrigin(2), endOfStream: false)
        _ = try await store.deleteLocally(.day(day1))
        let one = try await store.pointSink.commit(track(from: 0, count: 2, source: .watch), origin: watchOrigin(1), endOfStream: false)
        #expect(one.ackedSeq == 2)
        #expect(one.stored == 0)
        // The deletion already emptied the held batch of 2. Both points of batch 1 are dropped here: the released one,
        // and the last one, which the unfinished stream would hold but a delete covers, so it is not kept at all.
        #expect(one.droppedByTombstone == 2)
        let state = try await store.writer.read { db in
            try FilterStateRows.load(GRDBPointSink.streamKey(watchOrigin(1)), db)
        }
        #expect(state.previousRaw == nil && state.held == nil)
        #expect(try store.rowCount("watch_held") == 0)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func installsAreIndependent() async throws {
        let store = try PhoneStore.inMemory()
        let other = UUID()
        _ = try await store.pointSink.commit(track(from: 0, count: 2, source: .watch), origin: watchOrigin(1), endOfStream: false)
        let receipt = try await store.pointSink.commit(
            track(from: 500, count: 2, source: .watch), origin: watchOrigin(2, install: other), endOfStream: false)
        #expect(receipt.ackedSeq == 0)
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 1)
    }

    @Test func sequenceBelowOneIsRefusedAndWritesNothing() async throws {
        let store = try PhoneStore.inMemory()
        await #expect(throws: StoreError.invalidSequence(0)) {
            try await store.pointSink.commit(track(from: 0, count: 2, source: .watch), origin: watchOrigin(0), endOfStream: false)
        }
        #expect(try store.rowCount("point") == 0)
    }

    @Test func ackedSeqIsRepublishedAfterReopening() async throws {
        let db = try TempDatabase()
        do {
            let store = try db.open()
            for seq in 1...2 {
                _ = try await store.pointSink.commit(
                    track(from: Double(seq) * 100, count: 2, source: .watch), origin: watchOrigin(seq), endOfStream: false)
            }
        }
        let store = try db.open()
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 2)
    }
}
