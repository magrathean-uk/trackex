import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct WatchPrivacyGapTests {
    private func ms(_ point: Point) -> Int64 { point.timestamp.storeMilliseconds }

    private func circle(around metresNorth: Double) -> ZoneCircle {
        ZoneCircle(centre: Coordinate(latitude: north(metresNorth), longitude: baseLon), radiusMetres: 20)
    }

    /// The break the row itself holds, without the gaps `pendingPoints` lays over it; nil when no such row is stored.
    private func storedBreak(_ point: Point, install: UUID = watchInstall, in store: PhoneStore) async throws -> Bool? {
        try await store.writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE watch_install = ? AND t_ms = ?",
                              arguments: [install.uuidString, point.timestamp.storeMilliseconds])
        }
    }

    private func purged() async throws -> (PhoneStore, ZoneCircle) {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let area = circle(around: 150)
        let ticket = try await store.deleteLocally(.area(area))
        try await store.markInFlight(ticket.id.rawValue)
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
        return (store, area)
    }

    @Test func watchGapMovesToLateSameInstallSuccessorAcrossRelaunchAndReplay() async throws {
        let db = try TempDatabase()
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let initial = try db.open(clock: clock)
        let ticket = try await initial.deleteLocally(.area(circle(around: 150)))
        try await initial.markInFlight(ticket.id.rawValue)
        try await initial.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
        let other = UUID()
        let first = makePoint(0, source: .watch)
        let hidden = makePoint(10, metresNorth: 150, source: .watch)
        let nearer = makePoint(20, metresNorth: 300, source: .watch)
        let later = makePoint(30, metresNorth: 320, source: .watch)
        _ = try await initial.pointSink.commit([first, hidden], origin: watchOrigin(1), endOfStream: true)
        let nearerOther = makePoint(20, metresNorth: 305, source: .watch)
        _ = try await initial.pointSink.commit([nearerOther], origin: watchOrigin(1, install: other), endOfStream: true)

        let reopened = try db.open(clock: clock)
        _ = try await reopened.pointSink.commit([later], origin: watchOrigin(2), endOfStream: true)
        let batch = try #require(try await reopened.formBatch())
        try await reopened.markInFlight(batch.id)
        let submitted = try reopened.withCurrentBatchAndWatchGaps(batch.id) { points, gaps in
            #expect(points.contains { $0.uploadDeviceID == watchInstall.uuidString && $0.timestamp == later.timestamp })
            return gaps
        }
        #expect(submitted == [WatchPrivacyGap(deviceID: watchInstall.uuidString, afterMilliseconds: ms(hidden))])
        try await reopened.acknowledgeBatch(batch.id, watchPrivacyGaps: submitted)
        _ = try await reopened.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 4)
        _ = try await reopened.pointSink.commit([nearer], origin: watchOrigin(3), endOfStream: true)
        #expect(try await reopened.pointSink.commit([nearer], origin: watchOrigin(3), endOfStream: true).repeatedBatch)
        let pending = try await reopened.pendingPoints()
        let point = try #require(pending.first { $0.uploadDeviceID == watchInstall.uuidString && $0.timestamp == nearer.timestamp })
        #expect(point.breakBefore)
        #expect(try await storedBreak(nearer, in: reopened) == false)
        let replay = try #require(try await reopened.formBatch())
        #expect(try await reopened.watchPrivacyGapsForBatch(replay.id).isEmpty)
    }

    @Test func watchGapRecordedDuringOldHandoffRequeuesOnlyItsSafeInstall() async throws {
        let (store, _) = try await purged()
        let other = UUID()
        var later = makePoint(30, metresNorth: 320, source: .watch)
        later.breakBefore = true
        let otherPoint = makePoint(30, metresNorth: 350, source: .watch)
        _ = try await store.pointSink.commit([later], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.pointSink.commit([otherPoint], origin: watchOrigin(1, install: other), endOfStream: true)
        let old = try #require(try await store.formBatch())
        try await store.markInFlight(old.id)
        let oldGaps = try store.withCurrentBatchAndWatchGaps(old.id) { _, gaps in gaps }
        #expect(oldGaps.isEmpty)
        let hidden = makePoint(10, metresNorth: 150, source: .watch)
        _ = try await store.pointSink.commit([hidden], origin: watchOrigin(2), endOfStream: true)
        try await store.acknowledgeBatch(old.id, watchPrivacyGaps: oldGaps)
        let pending = try await store.pendingPoints()
        #expect(pending.count == 1)
        #expect(pending.first?.uploadDeviceID == watchInstall.uuidString)
        #expect(pending.first?.breakBefore == true)
        #expect(try await storedBreak(later, in: store) == true, "the original explicit break survives")
        #expect(try await storedBreak(otherPoint, install: other, in: store) == false)
        let retry = try #require(try await store.formBatch())
        let markers = try await store.watchPrivacyGapsForBatch(retry.id)
        #expect(markers == [WatchPrivacyGap(deviceID: watchInstall.uuidString, afterMilliseconds: ms(hidden))])

        // A nearer fix takes the gap over, so only its own break is left on the later one.
        let nearer = makePoint(20, metresNorth: 300, source: .watch)
        let nearerOther = makePoint(20, metresNorth: 305, source: .watch)
        _ = try await store.pointSink.commit([nearer], origin: watchOrigin(3), endOfStream: true)
        _ = try await store.pointSink.commit([nearerOther], origin: watchOrigin(2, install: other), endOfStream: true)
        let moved = try await store.pendingPoints()
        let own = moved.filter { $0.uploadDeviceID == watchInstall.uuidString }.sorted { $0.timestamp < $1.timestamp }
        #expect(own.map(\.timestamp) == [nearer, later].map(\.timestamp))
        #expect(own.map(\.breakBefore) == [true, true], "the gap on the nearer fix, the explicit break on the later one")
        #expect(try await storedBreak(nearer, in: store) == false, "the gap is not written into the row")
        #expect(try await storedBreak(later, in: store) == true)
        let others = moved.filter { $0.uploadDeviceID == other.uuidString }
        #expect(others.map(\.timestamp) == [nearerOther.timestamp])
        #expect(others.map(\.breakBefore) == [false], "the other install has no gap")
    }

}
