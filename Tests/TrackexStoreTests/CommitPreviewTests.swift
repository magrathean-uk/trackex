import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// `GRDBPointSink.preview` (the import preview's dry run) predicts the commit and writes nothing.
@Suite struct CommitPreviewTests {
    @Test func watchPreviewKeysStoredAndSeenPointsByInstall() async throws {
        let store = try PhoneStore.inMemory()
        let a = UUID(), b = UUID()
        // The same time at two positions: two Watches' own fixes, not one fix sent twice.
        let point = makePoint(0, source: .watch)
        let other = makePoint(0, metresNorth: 200, source: .watch)
        let firstOrigin = watchOrigin(1, install: a)
        let secondOrigin = watchOrigin(1, install: b)
        let first = try await store.pointSink.preview([point], origin: firstOrigin)
        let second = try await store.pointSink.preview([other], origin: secondOrigin, excluding: Set(first.keys))
        #expect(first.receipt.stored == 1)
        #expect(second.receipt.stored == 1)
        _ = try await store.pointSink.commit([point], origin: firstOrigin, endOfStream: true)
        let after = try await store.pointSink.preview([other], origin: secondOrigin)
        #expect(after.receipt.stored == 1)
        let duplicate = try await store.pointSink.preview([point], origin: firstOrigin)
        #expect(duplicate.receipt.duplicates == 1)
        let commit = try await store.pointSink.commit([other], origin: secondOrigin, endOfStream: true)
        #expect(commit.stored == after.receipt.stored)
        #expect(commit.duplicates == after.receipt.duplicates)
        #expect(try await store.pendingPoints().count == 2)
    }

    @Test func anIdenticalWatchReplayStoresAndQueuesNothingMore() async throws {
        let store = try PhoneStore.inMemory()
        let a = UUID(), b = UUID()
        let point = makePoint(0, source: .watch)
        _ = try await store.pointSink.commit([point], origin: watchOrigin(1, install: a), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.count == 1)

        // The same batch sent again.
        let resent = try await store.pointSink.commit([point], origin: watchOrigin(1, install: a), endOfStream: true)
        #expect(resent == PointSinkReceipt(ackedSeq: 1, repeatedBatch: true))

        // The same fix under the same install's next number.
        let sameInstall = try await store.pointSink.preview([point], origin: watchOrigin(2, install: a))
        let sameCommit = try await store.pointSink.commit([point], origin: watchOrigin(2, install: a), endOfStream: true)
        #expect(sameInstall.receipt.stored == sameCommit.stored)
        #expect(sameInstall.receipt.duplicates == sameCommit.duplicates)
        #expect(sameCommit == PointSinkReceipt(duplicates: 1, ackedSeq: 2))

        // The same time and position under another install: the commit takes it as the fix already stored.
        let twin = try await store.pointSink.preview([point], origin: watchOrigin(1, install: b))
        let twinCommit = try await store.pointSink.commit([point], origin: watchOrigin(1, install: b), endOfStream: true)
        #expect(twinCommit == PointSinkReceipt(duplicates: 1, ackedSeq: 1))
        #expect(twin.receipt.stored == twinCommit.stored)
        #expect(twin.receipt.duplicates == twinCommit.duplicates)
        #expect(twin.keys.isEmpty)

        #expect(try await store.pendingPoints() == pending)
        #expect(try store.rowCount("point") == 1)
        #expect(try await store.pointSink.ackedSeq(installID: a) == 2)
        #expect(try await store.pointSink.ackedSeq(installID: b) == 1)
    }

    /// A new install sends the same batch: neither route of one preview may count it twice.
    @Test func aReplayToANewInstallIsADuplicateAcrossPreviewedRoutes() async throws {
        let store = try PhoneStore.inMemory()
        let point = makePoint(0, source: .watch)
        let first = try await store.pointSink.preview([point], origin: watchOrigin(1, install: UUID()))
        let replay = try await store.pointSink.preview(
            [point], origin: watchOrigin(1, install: UUID()), excluding: Set(first.keys))
        #expect(replay.receipt.stored == 0 && replay.receipt.duplicates == 1)
    }

    @Test func previewMatchesTheCommitAndWritesNothing() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400 * 3))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let zone = ZoneCircle(centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        // Ten points of the route are stored already, and day 2 is deleted.
        let route = track(from: 0, count: 41, source: .gpx)
        _ = try await store.pointSink.commit(Array(route[0..<10]), origin: .gpx(routeID: "earlier"), endOfStream: true)
        let tail = track(from: 86_400, count: 5, startMetres: 2_000, source: .gpx)
        _ = try await store.deleteLocally(.day(day2))
        let points = route + tail
        let pointsBefore = try store.rowCount("point")
        let pendingBefore = try store.rowCount("pending_upload")

        let preview = try await store.pointSink.preview(points, origin: .gpx(routeID: "file#0"))
        #expect(try store.rowCount("point") == pointsBefore)
        #expect(try store.rowCount("pending_upload") == pendingBefore)
        #expect(try store.filterStateBytes(.gpx(routeID: "file#0")) == nil)

        let receipt = try await store.pointSink.commit(points, origin: .gpx(routeID: "file#0"), endOfStream: true)
        #expect(preview.receipt == receipt)
        #expect(receipt.droppedInZone > 0)
        #expect(receipt.droppedByTombstone == 5)
        #expect(receipt.duplicates == 10)
        #expect(preview.keys.count == receipt.stored)
    }

    @Test func keysSeenInEarlierRoutesCountAsDuplicates() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 6, source: .gpx)
        let first = try await store.pointSink.preview(points, origin: .gpx(routeID: "a#0"))
        let second = try await store.pointSink.preview(
            points, origin: .gpx(routeID: "a#1"), excluding: Set(first.keys))
        #expect(first.receipt.stored == 6)
        #expect(second.receipt == PointSinkReceipt(stored: 0, duplicates: 6))
    }
}

/// `GRDBPointSink.rulesRevision`: what an import preview captures so its commit can tell the zones or
/// deletions changed since (review finding 5).
@Suite struct RulesRevisionTests {
    @Test func revisionChangesWithZonesAndDeletionsOnly() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400 * 3))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let start = try await store.pointSink.rulesRevision()
        _ = try await store.pointSink.commit(track(from: 0, count: 4, source: .gpx), origin: .gpx(routeID: "a"), endOfStream: true)
        #expect(try await store.pointSink.rulesRevision() == start)

        var zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(
            centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50))
        try await store.zoneStore.save(zone)
        let withZone = try await store.pointSink.rulesRevision()
        #expect(withZone != start)
        zone.circle.radiusMetres = 80
        try await store.zoneStore.save(zone)
        let widened = try await store.pointSink.rulesRevision()
        #expect(widened != withZone)

        _ = try await store.deleteLocally(.day(day2))
        #expect(try await store.pointSink.rulesRevision() != widened)
    }
}
