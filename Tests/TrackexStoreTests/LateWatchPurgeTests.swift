import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct LateWatchPurgeTests {
    private func purged() async throws -> PhoneStore {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 20)
        let ticket = try await store.deleteLocally(.area(area))
        try await store.markInFlight(ticket.id.rawValue)
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)

        return store
    }

    @Test func droppedFixWithoutSuccessorCarriesGapIntoLaterDelivery() async throws {
        let store = try await purged()
        let first = makePoint(0, source: .watch)
        let hidden = makePoint(10, metresNorth: 150, source: .watch)
        let successor = makePoint(20, metresNorth: 300, source: .watch)
        _ = try await store.pointSink.commit([first], origin: watchOrigin(1), endOfStream: true)
        let receipt = try await store.pointSink.commit([hidden], origin: watchOrigin(2), endOfStream: true)
        #expect(receipt.droppedByTombstone == 1)
        let before = try #require(try await store.formBatch())
        #expect(try await store.watchPrivacyGapsForBatch(before.id).isEmpty)
        try await store.markInFlight(before.id)
        try await store.acknowledgeBatch(before.id)

        _ = try await store.pointSink.commit([successor], origin: watchOrigin(3), endOfStream: true)
        let after = try #require(try await store.formBatch())
        // The local view derives the break. The wire carries a movable marker so
        // a closer successor arriving later can inherit it.
        let pending = try await store.pendingPoints(on: successor.day)
        #expect(pending.contains { $0.timestamp == successor.timestamp && $0.breakBefore })
        #expect(try await store.watchPrivacyGapsForBatch(after.id) == [
            WatchPrivacyGap(deviceID: watchInstall.uuidString, afterMilliseconds: hidden.timestamp.storeMilliseconds)
        ])
    }

    @Test(arguments: [false, true])
    func reverseArrivalRepairsAcknowledgedSuccessorOnlyBeforeCutoff(afterPurge: Bool) async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + (afterPurge ? -100 : 100)))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 20)
        let ticket = try await store.deleteLocally(.area(area))
        try await store.markInFlight(ticket.id.rawValue)
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
        let later = makePoint(20, metresNorth: 300, source: .watch)
        _ = try await store.pointSink.commit([later], origin: watchOrigin(1), endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.acknowledgeBatch(batch.id)
        let earlier = makePoint(0, source: .watch)
        let origin = watchOrigin(1, install: UUID())
        _ = try await store.pointSink.commit([earlier], origin: origin, endOfStream: true)
        let replay = try await store.pointSink.commit([earlier], origin: origin, endOfStream: true)
        #expect(replay.repeatedBatch)
        let pending = try await store.pendingPoints()
        #expect(pending.count == (afterPurge ? 1 : 2))
        #expect(pending.contains { $0.timestamp == later.timestamp && $0.breakBefore } == !afterPurge)
    }

    @Test(arguments: [false, true])
    func neitherCheckpointNorHeldBatchRestoresAPurgedCoordinate(finished: Bool) async throws {
        let store = try await purged()
        let hidden = makePoint(10, metresNorth: 150, source: .watch)
        let later = makePoint(20, metresNorth: 150, source: .watch)
        _ = try await store.pointSink.commit([hidden], origin: watchOrigin(1), endOfStream: finished)
        _ = try await store.pointSink.commit([later], origin: watchOrigin(3), endOfStream: true)
        try await store.writer.read { db in
            let stream = GRDBPointSink.streamKey(watchOrigin(1))
            let state = try FilterStateRows.load(stream, db)
            let watermark = try FilterStateRows.checkpoint(stream, db).watermark
            let blobs = try Data.fetchAll(db, sql: "SELECT points FROM watch_held")
            let batches = try blobs.map(HeldBatch.decoded)
            #expect(state.previousRaw == nil && state.held == nil)
            #expect(watermark == hidden.timestamp.storeMilliseconds)
            #expect(batches.count == 1 && batches[0].points.isEmpty)
        }
        let receipt = try await store.pointSink.commit([], origin: watchOrigin(2), endOfStream: true)
        #expect(receipt.ackedSeq == 3)
    }

    @Test(arguments: [false, true])
    func anUnsentDetourDoesNotHideAnUploadCrossing(quarantined: Bool) async throws {
        let store = try await purged()
        let first = makePoint(0, source: .watch)
        var middle = makePoint(60, metresNorth: 150, source: .watch)
        middle.longitude += 0.0003
        let last = makePoint(120, metresNorth: 300, source: .watch)
        for (index, point) in [first, middle, last].enumerated() {
            _ = try await store.pointSink.commit([point], origin: watchOrigin(index + 1), endOfStream: true)
            if quarantined && index < 2 {
                let next = try #require(try await store.formBatch())
                try await store.markInFlight(next.id)
                if index == 0 {
                    try await store.acknowledgeBatch(next.id)
                } else {
                    try await store.quarantine(next.id, errorCode: "invalid_body")
                }
            }
        }
        let batch = try #require(try await store.formBatch())
        let upload = try await store.batchUpload(batch.id)
        #expect(upload.last?.breakBefore == quarantined)
        if !quarantined {
            #expect(upload.count == 3)
            #expect(upload.allSatisfy { $0.keep })
        }
    }

    @Test func closerSuccessorMovesTheGapBeforeHandoff() async throws {
        let store = try await purged()
        let track = [(0.0, 0.0), (30, 330), (10, 150), (20, 300)]
        for (index, sample) in track.enumerated() {
            let point = makePoint(sample.0, metresNorth: sample.1, source: .watch)
            _ = try await store.pointSink.commit([point], origin: watchOrigin(index + 1), endOfStream: true)
        }
        let pending = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        #expect(pending.map(\.breakBefore) == [false, true, false])
        let batch = try #require(try await store.formBatch())
        let upload = try await store.batchUpload(batch.id)
        #expect(upload.allSatisfy { !$0.breakBefore })
        #expect(try await store.watchPrivacyGapsForBatch(batch.id).count == 1)
    }

    /// A day delete leaves no position of the day in the filter state or in a batch held above a gap.
    @Test func aDayDeleteRemovesTheDaysWatchPositionsKeptOutsideThePoints() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 7200))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let last = makePoint(10, source: .watch)
        // Dated after the deletion, but already on the phone when it runs: a Watch clock ahead. It goes with the day.
        let ahead = makePoint(10_800, source: .watch)
        let nextDay = makePoint(86_400, source: .watch)
        _ = try await store.pointSink.commit([makePoint(0, source: .watch), last], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.pointSink.commit(
            [makePoint(3600, source: .watch), ahead, nextDay], origin: watchOrigin(3), endOfStream: true)

        _ = try await store.deleteLocally(.day(day1))
        try await store.writer.read { db in
            let stream = GRDBPointSink.streamKey(watchOrigin(1))
            let state = try FilterStateRows.load(stream, db)
            let watermark = try FilterStateRows.checkpoint(stream, db).watermark
            let batches = try Data.fetchAll(db, sql: "SELECT points FROM watch_held").map(HeldBatch.decoded)
            #expect(state.previousRaw == nil && state.held == nil)
            #expect(watermark == last.timestamp.storeMilliseconds)
            #expect(batches.map { $0.points.map(\.timestamp) } == [[nextDay.timestamp]], "another day's point stays")
        }
        #expect(try store.rowCount("deleted_fix") == 1, "only the clock-ahead fix needs a key")
        // Recorded after the deletion and received after it: the delete does not reach it.
        let since = makePoint(7300, source: .watch)
        let receipt = try await store.pointSink.commit([since], origin: watchOrigin(2), endOfStream: true)
        #expect(receipt.ackedSeq == 3)
        #expect(receipt.stored == 2)
        #expect(receipt.droppedByTombstone == 0)
        // A new install sending the removed fix again does not restore it.
        let replay = try await store.pointSink.commit([ahead], origin: watchOrigin(1, install: UUID()), endOfStream: true)
        #expect(replay.stored == 0 && replay.droppedByTombstone == 1)
        #expect(try await store.pendingPoints().map(\.timestamp) == [since.timestamp, nextDay.timestamp])
    }

    /// A store an earlier build left with positions of a deleted day in both places is cleaned when it opens.
    @Test func openingTheStoreRemovesWatchPositionsOfADayDeletedBefore() async throws {
        let database = try TempDatabase()
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 7200))
        let store = try database.open(clock: clock)
        let stream = GRDBPointSink.streamKey(watchOrigin(1))
        let last = makePoint(10, source: .watch)
        _ = try await store.pointSink.commit([makePoint(0, source: .watch), last], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.pointSink.commit([makePoint(3600, source: .watch)], origin: watchOrigin(3), endOfStream: true)
        let (state, held) = try await store.writer.read { db in
            (try Data.fetchOne(db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [stream]),
             try Data.fetchOne(db, sql: "SELECT points FROM watch_held"))
        }
        _ = try await store.deleteLocally(.day(day1))
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE filter_state SET state = ? WHERE stream = ?", arguments: [state, stream])
            try db.execute(sql: "UPDATE watch_held SET points = ?", arguments: [held])
        }
        try store.close()

        try await database.open(clock: clock).writer.read { db in
            #expect(try FilterStateRows.load(stream, db).previousRaw == nil)
            #expect(try FilterStateRows.checkpoint(stream, db).watermark == last.timestamp.storeMilliseconds)
            let batches = try Data.fetchAll(db, sql: "SELECT points FROM watch_held").map(HeldBatch.decoded)
            #expect(batches.map(\.points) == [[]])
        }
    }

    @Test func aDayDeleteKeepsTheBreakTheWatchStreamOwes() async throws {
        let store = try PhoneStore.inMemory(clock: TestClock(Date(timeIntervalSince1970: noonDay1 + 7200)).function)
        _ = try await store.pointSink.commit([makePoint(0, source: .watch)], origin: watchOrigin(1), endOfStream: true)
        let stream = GRDBPointSink.streamKey(watchOrigin(1))
        try await store.writer.write { db in try FilterStateRows.oweBreak(stream, db) }
        _ = try await store.deleteLocally(.day(day1))
        let state = try await store.writer.read { db in try FilterStateRows.load(stream, db) }
        #expect(state.previousRaw == nil)
        #expect(state.previousRawInside)
    }
}
