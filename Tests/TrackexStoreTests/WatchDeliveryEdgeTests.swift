import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A zone crossing between two watch transfers is judged by the phone's zones (#212).
@Suite struct WatchDeliveryEdgeTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 100)

    private struct Stored: Decodable, Equatable {
        var previousRaw: Point?
        var previousRawInside: Bool
        var held: Point?
    }

    private func decoded(_ data: Data?) throws -> Stored? {
        try data.map { try JSONDecoder().decode(Stored.self, from: $0) }
    }

    private func batch(_ start: TimeInterval, _ metres: [Double]) -> [Point] {
        metres.enumerated().map { makePoint(start + Double($0.offset) * 10, metresNorth: $0.element, source: .watch) }
    }

    @Test func aCrossingBetweenTwoTransfersGetsABreakAndARetryAddsNothing() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let first = batch(0, [300, 320, 340, 360, 380])
        let second = batch(50, [620, 640, 660])
        _ = try await store.pointSink.commit(first, origin: watchOrigin(1), endOfStream: true)
        let afterFirst = try await store.pendingPoints()
        #expect(afterFirst.count == first.count)

        _ = try await store.pointSink.commit(second, origin: watchOrigin(2), endOfStream: true)
        let all = try await store.pendingPoints()
        let added = all.filter { $0.timestamp > first.last!.timestamp }
        #expect(all.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        let firstAfterGap = try #require(added.min { $0.timestamp < $1.timestamp })
        #expect(firstAfterGap.synthetic)
        #expect(added.contains { $0.breakBefore })
        #expect(added.filter { !$0.synthetic }.count == second.count)

        let retry = try await store.pointSink.commit(second, origin: watchOrigin(2), endOfStream: true)
        #expect(retry.repeatedBatch)
        #expect(try await store.pendingPoints().count == all.count)
    }

    @Test func aLateBatchBelowTheFloorIsNotJoinedToTheKeptEdge() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        _ = try await store.pointSink.commit(batch(200, [300, 320, 340, 360, 380]), origin: watchOrigin(1), endOfStream: true)
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 5)
        let edge = try #require(try store.filterStateBytes(watchOrigin(1)))

        let late = batch(100, [620, 640, 660])
        let receipt = try await store.pointSink.commit(late, origin: watchOrigin(3), endOfStream: true)
        #expect(receipt.stored == late.count)
        #expect(try await store.pendingPoints().allSatisfy { !$0.synthetic })
        // JSONEncoder does not fix key order, so the states are compared decoded.
        #expect(try decoded(store.filterStateBytes(watchOrigin(1))) == decoded(edge))
    }

    @Test func aLateBatchBreaksTheStoredSuccessorItsEdgeCrossesAZoneTo() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 1)
        _ = try await store.pointSink.commit(batch(20, [700]), origin: watchOrigin(2), endOfStream: true)
        #expect(try store.filterStateBytes(watchOrigin(2)) != nil)

        _ = try await store.pointSink.commit(batch(10, [300]), origin: watchOrigin(1), endOfStream: true)
        let pending = try await store.pendingPoints()
        let successor = try #require(pending.first { $0.timestamp == makePoint(20).timestamp })
        #expect(successor.breakBefore)
    }

    /// Round 3 medium 1: a late batch between two stored neighbours, each across the zone, commits and breaks both
    /// its own first fix and the successor.
    @Test func aLateBatchBetweenTwoNeighboursAcrossAZoneCommitsAndBreaksBoth() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        _ = try await store.pointSink.commit(batch(0, [300]), origin: watchOrigin(1), endOfStream: true)
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 2)
        _ = try await store.pointSink.commit(batch(20, [300]), origin: watchOrigin(3), endOfStream: true)

        let receipt = try await store.pointSink.commit(batch(10, [700]), origin: watchOrigin(2), endOfStream: true)
        #expect(receipt.stored == 1)
        let pending = try await store.pendingPoints()
        #expect(pending.first { $0.timestamp == makePoint(10).timestamp }?.breakBefore == true)
        #expect(pending.first { $0.timestamp == makePoint(20).timestamp }?.breakBefore == true)
    }

    /// Round 3 medium 2: a checkpoint scrubbed down to an owed break still knows how far the stream has got, so a
    /// late batch is handled as late and the live owed break stays for the next live fix.
    @Test func aLateBatchAfterTheCheckpointLostItsPositionIsStillLate() async throws {
        let store = try PhoneStore.inMemory()
        let east = Zone(id: UUID(), name: "East", circle: ZoneCircle(
            centre: Coordinate(latitude: north(1000), longitude: baseLon), radiusMetres: 100))
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        try await store.zoneStore.save(east)
        _ = try await store.pointSink.raiseFloor(installID: watchInstall, ackedThrough: 1)
        _ = try await store.pointSink.commit(batch(20, [700, 1000]), origin: watchOrigin(2), endOfStream: true)
        try await store.zoneStore.remove(id: east.id)

        _ = try await store.pointSink.commit(batch(10, [300]), origin: watchOrigin(1), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.first { $0.timestamp == makePoint(20).timestamp }?.breakBefore == true)
        let state = try #require(try decoded(store.filterStateBytes(watchOrigin(1))))
        #expect(state.previousRaw == nil && state.previousRawInside)
    }

    @Test func eachTransferStillStoresItsLastPoint() async throws {
        let store = try PhoneStore.inMemory()
        let points = batch(0, [0, 15, 30])
        let receipt = try await store.pointSink.commit(points, origin: watchOrigin(1), endOfStream: true)
        #expect(receipt.stored == points.count)
    }

    @Test func equalTimestampInstallsAreIndependentlyAcknowledgedAndReplayed() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let other = UUID()
        let fix = batch(0, [300]), otherFix = batch(0, [305])
        let first = try await store.pointSink.commit(fix, origin: watchOrigin(1), endOfStream: true)
        let second = try await store.pointSink.commit(otherFix, origin: watchOrigin(1, install: other), endOfStream: true)
        #expect(first.ackedSeq == 1)
        #expect(first.stored == 1)
        #expect(second.ackedSeq == 1)
        #expect(second.stored == 1)
        #expect(try await store.pointSink.commit(fix, origin: watchOrigin(1), endOfStream: true).repeatedBatch)
        #expect(try await store.pointSink.commit(otherFix, origin: watchOrigin(1, install: other), endOfStream: true).repeatedBatch)
        #expect(try await store.pendingPoints().count == 2)
    }
}
