import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A repeated Watch batch that brings a break its first copy did not carry: the break is kept, no point is added.
@Suite struct RepeatedBreakTests {
    private func batch(_ seq: Int, broken: Bool = false) -> [Point] {
        var points = track(from: Double(seq) * 100, count: 3, startMetres: Double(seq) * 100, source: .watch)
        points[0].breakBefore = broken
        return points
    }

    /// 1 is stored and 3 held above the missing 2; with `floor`, 3 is stored as well.
    private func seeded(floor: Bool) async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        for seq in [1, 3] { _ = try await store.pointSink.commit(batch(seq), origin: watchOrigin(seq), endOfStream: true) }
        if floor { #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2).ackedSeq == 3) }
        return store
    }

    private func times(_ points: [Point]) -> [Date] { points.map(\.timestamp) }

    private func uploadAll(_ store: PhoneStore) async throws {
        let upload = try #require(try await store.formBatch())
        try await store.markInFlight(upload.id)
        _ = try store.withCurrentBatch(upload.id) { $0 }
        try await store.acknowledgeBatch(upload.id)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func aHeldBatchTakesTheBreakAndKeepsItsPoints() async throws {
        let store = try await seeded(floor: false)
        let repeated = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        #expect(repeated == PointSinkReceipt(ackedSeq: 1, repeatedBatch: true))
        // A plain copy that comes later does not take it away.
        _ = try await store.pointSink.commit(batch(3), origin: watchOrigin(3), endOfStream: true)
        #expect(try store.rowCount("watch_held") == 1)
        #expect(try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2).stored == 3)
        let pending = try await store.pendingPoints()
        #expect(times(pending) == times(batch(1) + batch(3)))
        #expect(pending.map(\.breakBefore) == [false, false, false, true, false, false])
    }

    @Test func aStoredAndUploadedBatchTakesTheBreakAndSendsThatPointAgain() async throws {
        let store = try await seeded(floor: true)
        try await uploadAll(store)
        let repeated = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        #expect(repeated == PointSinkReceipt(ackedSeq: 3, repeatedBatch: true, queuedGapCarrier: true))
        let pending = try await store.pendingPoints()
        #expect(times(pending) == [batch(3)[0].timestamp] && pending[0].breakBefore)
        #expect(try store.rowCount("point") == 6)

        try await uploadAll(store)
        let again = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        #expect(again == PointSinkReceipt(ackedSeq: 3, repeatedBatch: true))
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// A zone hides the point with the break: it is not stored, and the next one carries the break already.
    @Test(arguments: [false, true])
    func aBreakOnAHiddenPointStaysWithTheNextOne(floor: Bool) async throws {
        let store = try PhoneStore.inMemory()
        let circle = ZoneCircle(centre: batch(3)[0].coordinate, radiusMetres: 10)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
        for seq in [1, 3] { _ = try await store.pointSink.commit(batch(seq), origin: watchOrigin(seq), endOfStream: true) }
        if floor { _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2) }
        _ = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        if !floor { _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2) }
        let pending = try await store.pendingPoints()
        #expect(!pending.contains { $0.timestamp == batch(3)[0].timestamp })
        #expect(pending.filter { $0.timestamp > batch(3)[0].timestamp }.map(\.breakBefore) == [true, false])
    }

    /// A zone saved since covers the whole stored batch, the last one, so no stored point can carry the break. No
    /// covered point is sent again; the stream owes the break and the next point recorded gets it.
    @Test func aBreakOnAPointCoveredSinceItsUploadGoesToTheNextRecordedOne() async throws {
        let store = try await seeded(floor: true)
        try await uploadAll(store)
        let circle = ZoneCircle(centre: batch(3)[1].coordinate, radiusMetres: 40)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
        let covered = ZoneSet(circles: [circle])
        #expect(batch(3).allSatisfy { covered.contains($0) } && !batch(4).contains { covered.contains($0) })
        _ = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        #expect(try await store.pendingPoints().isEmpty)
        _ = try await store.pointSink.commit(batch(4), origin: watchOrigin(4), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.first?.breakBefore == true)
        #expect(!pending.contains { covered.contains($0) })
    }

    /// The repaired fix was uploaded and a zone now hides it, with nothing stored after it. The next fix comes after a
    /// sampling gap, which discards the last position, and must still carry the break, also after a restart.
    @Test func aBreakOnTheLastUploadedFixNowHiddenIsOwedPastARestartAndASamplingGap() async throws {
        let database = try TempDatabase()
        let circle = ZoneCircle(centre: batch(1)[2].coordinate, radiusMetres: 10)
        var repair = batch(1)
        repair[2].breakBefore = true
        let answer = PointSinkReceipt(ackedSeq: 1, repeatedBatch: true)
        do {
            let store = try database.open()
            _ = try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: true)
            try await uploadAll(store)
            try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
            #expect(try await store.pointSink.commit(repair, origin: watchOrigin(1), endOfStream: true) == answer)
        }
        let store = try database.open()
        #expect(try await store.pointSink.commit(repair, origin: watchOrigin(1), endOfStream: true) == answer)
        #expect(try await store.pendingPoints().isEmpty)
        let state = try await store.writer.read { db in
            try FilterStateRows.load("watch:\(watchInstall.uuidString)", db)
        }
        #expect(state == ZoneFilterState(previousRaw: nil, previousRawInside: true), "no position is kept")

        let next = track(from: 2000, count: 2, startMetres: 300, source: .watch)
        _ = try await store.pointSink.commit(next, origin: watchOrigin(2), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(times(pending) == times(next))
        #expect(pending.map(\.breakBefore) == [true, false])
        try await uploadAll(store)
        let again = try await store.pointSink.commit(repair, origin: watchOrigin(1), endOfStream: true)
        #expect(again == PointSinkReceipt(ackedSeq: 2, repeatedBatch: true), "the next fix has the break already")
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// The same while the stream holds its latest fix back: that fix is the next one the hub gets.
    @Test func aBreakOnAHiddenUploadedFixGoesOntoTheHeldOne() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: false)
        try await uploadAll(store)
        let circle = ZoneCircle(centre: batch(1)[1].coordinate, radiusMetres: 10)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
        var repair = batch(1)
        repair[1].breakBefore = true
        let copy = try await store.pointSink.commit(repair, origin: watchOrigin(1), endOfStream: true)
        #expect(copy == PointSinkReceipt(ackedSeq: 1, repeatedBatch: true))
        _ = try await store.pointSink.commit([], origin: watchOrigin(2), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(times(pending) == [batch(1)[2].timestamp])
        #expect(pending.map(\.breakBefore) == [true])
    }

    /// The repaired fix is sent and now hidden. The only fix after it that the zones leave is a managed one, sent
    /// already, of another Watch and a later day, so it cannot carry the break. Failing condition before: that fix
    /// counted as a carrier, so neither a gap nor the stream kept the break.
    @Test func aSentManagedFixOfAnotherDayIsNoCarrier() async throws {
        let (store, circle) = try await hiddenBeforeManaged(at: 86_460)
        var repair = batch(1)
        repair[2].breakBefore = true
        _ = try await store.pointSink.commit(repair, origin: watchOrigin(1), endOfStream: true)
        #expect(try await store.pendingPoints().isEmpty, "neither the hidden nor the sent fix goes again")

        _ = try await store.pointSink.commit(
            [makePoint(86_520, metresNorth: 1100, source: .watch)], origin: watchOrigin(2), endOfStream: true)
        _ = try await store.pointSink.commit(
            [makePoint(86_530, metresNorth: 1115, source: .watch)], origin: watchOrigin(3), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.breakBefore) == [true, false])
        #expect(!pending.contains { circle.contains($0) })
    }

    /// On the same day a gap record carries the break, and the stream does not owe it a second time. Guards the
    /// stricter carrier rule, which alone would add that second debt.
    @Test func aSentManagedFixOfTheSameDayLeavesOneGap() async throws {
        let (store, _) = try await hiddenBeforeManaged(at: 170)
        var repair = batch(1)
        repair[2].breakBefore = true
        _ = try await store.pointSink.commit(repair, origin: watchOrigin(1), endOfStream: true)
        let (gaps, state) = try await store.writer.read { db in
            try (Int64.fetchAll(db, sql: "SELECT after_ms FROM watch_privacy_gap"),
                 FilterStateRows.load("watch:\(watchInstall.uuidString)", db))
        }
        #expect(gaps == [batch(1)[2].timestamp.storeMilliseconds])
        #expect(state == ZoneFilterState(), "no second debt")
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// Batch 1, then another Watch's managed fix 1000 m north at `second`, all sent; a zone saved afterwards covers
    /// batch 1.
    private func hiddenBeforeManaged(at second: TimeInterval) async throws -> (PhoneStore, ZoneSet) {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(batch(1), origin: watchOrigin(1), endOfStream: true)
        try await uploadAll(store)
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        _ = try await store.pointSink(managedInputPosition: { position }).commit(
            [makePoint(second, metresNorth: 1000, source: .watch)], origin: watchOrigin(1, install: UUID()),
            endOfStream: true)
        let upload = try #require(try await store.formBatch())
        try await store.markInFlight(upload.id)
        try store.withCurrentBatchAndInput(upload.id) { _, _, _, _, _ in }
        try await store.acknowledgeBatch(upload.id)
        let circle = ZoneCircle(centre: batch(1)[1].coordinate, radiusMetres: 40)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
        // The zone write leaves the first stream anchored at the zone and owing a break by itself. Clear that, so the
        // test sees only what the repeated batch keeps.
        try await store.writer.write { db in
            try FilterStateRows.save(ZoneFilterState(), stream: "watch:\(watchInstall.uuidString)", db)
        }
        return (store, ZoneSet(circles: [circle]))
    }

    /// A deleted point stays deleted, also when the copy with the break names it again.
    @Test(arguments: [false, true])
    func aRepeatedBreakBringsNoDeletedPointBack(floor: Bool) async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 5000))
        let database = try TempDatabase()
        let store = try database.open(clock: clock)
        for seq in [1, 3] { _ = try await store.pointSink.commit(batch(seq), origin: watchOrigin(seq), endOfStream: true) }
        if floor { _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2) }
        _ = try await store.deleteLocally(.day(day1))
        let copy = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        #expect(copy.repeatedBatch && copy.stored == 0)
        if !floor { _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2) }
        #expect(try store.rowCount("point") == 0)
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// The phone app ends before the write is complete: the batch is not acknowledged, so the copy comes again.
    @Test func aFailedWriteLeavesTheHeldBatchForTheNextCopy() async throws {
        let store = try await seeded(floor: false)
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse BEFORE UPDATE ON watch_held BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        await #expect(throws: (any Error).self) {
            try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        }
        #expect(try await store.pointSink.ackedSeq(installID: watchInstall) == 1)
        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse") }
        _ = try await store.pointSink.commit(batch(3, broken: true), origin: watchOrigin(3), endOfStream: true)
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2)
        #expect(try await store.pendingPoints().filter(\.breakBefore).map(\.timestamp) == [batch(3)[0].timestamp])
    }
}
