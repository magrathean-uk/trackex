import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// `GRDBPointSink.preview` (the import preview's dry run) predicts the commit and writes nothing.
@Suite struct CommitPreviewTests {
    @Test func watchPreviewUsesInstallIdentityForStoredAndSeenKeys() async throws {
        let store = try PhoneStore.inMemory()
        let a = UUID(), b = UUID()
        let point = makePoint(0, source: .watch)
        let firstOrigin = PointOrigin.watch(WatchBatchKey(installID: a, seq: 1))
        let secondOrigin = PointOrigin.watch(WatchBatchKey(installID: b, seq: 1))
        let first = try await store.pointSink.preview([point], origin: firstOrigin)
        let second = try await store.pointSink.preview([point], origin: secondOrigin, excluding: Set(first.keys))
        #expect(first.receipt.stored == 1)
        #expect(second.receipt.stored == 1)
        _ = try await store.pointSink.commit([point], origin: firstOrigin, endOfStream: true)
        let after = try await store.pointSink.preview([point], origin: secondOrigin)
        #expect(after.receipt.stored == 1)
        let duplicate = try await store.pointSink.preview([point], origin: firstOrigin)
        #expect(duplicate.receipt.duplicates == 1)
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
