import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A duplicate of a withdrawn fix that carries a break passes it to a new fix of the same delivery, in either wire
/// order, and the delivery commits (round 4 medium 1).
@Suite struct DuplicateBreakTests {
    @Test func duplicateBreakTargetsItsWatchInstall() async throws {
        let store = try PhoneStore.inMemory()
        let a = UUID(), b = UUID()
        let point = makePoint(0, source: .watch), otherWatch = makePoint(0, metresNorth: 5, source: .watch)
        func origin(_ id: UUID, _ seq: Int) -> PointOrigin { .watch(WatchBatchKey(installID: id, seq: seq)) }
        _ = try await store.pointSink.commit([otherWatch], origin: origin(a, 1), endOfStream: true)
        _ = try await store.pointSink.commit([point], origin: origin(b, 1), endOfStream: true)
        var duplicate = point
        duplicate.breakBefore = true
        _ = try await store.pointSink.commit([duplicate], origin: origin(b, 2), endOfStream: true)
        let pending = try await store.pendingPoints()
        #expect(pending.count == 2)
        #expect(pending.first { $0.uploadDeviceID == a.uuidString }?.breakBefore == false)
        #expect(pending.first { $0.uploadDeviceID == b.uuidString }?.breakBefore == true)
    }

    private let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)

    /// P uploaded, X withdrawn by a zone that is then removed; returns X and the fix Y that follows it.
    private func withdrawnFix(_ store: PhoneStore) async throws -> (x: Point, y: Point) {
        let p = makePoint(0, metresNorth: 0, source: .watch)
        let x = makePoint(10, metresNorth: 500, source: .watch)
        _ = try await store.pointSink.commit([p, x], origin: watchOrigin(1), endOfStream: true)
        let id = UUID()
        try await store.zoneStore.save(Zone(id: id, name: "Home", circle: zone))
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        _ = try store.withCurrentBatch(batch.id) { $0 }
        try await store.acknowledgeBatch(batch.id)
        try await store.zoneStore.remove(id: id)
        #expect(try await store.pendingPoints().isEmpty)
        var copy = x
        copy.breakBefore = true
        return (copy, makePoint(20, metresNorth: 1000, source: .watch))
    }

    @Test(arguments: [false, true])
    func theNextFixOfTheDeliveryCarriesTheBreak(newFixFirst: Bool) async throws {
        let store = try PhoneStore.inMemory()
        let (x, y) = try await withdrawnFix(store)
        let delivery = newFixFirst ? [y, x] : [x, y]
        let receipt = try await store.pointSink.commit(delivery, origin: watchOrigin(2), endOfStream: true)
        #expect(receipt.stored == 1)
        let pending = try await store.pendingPoints()
        #expect(pending.map(\.timestamp) == [y.timestamp])
        #expect(pending.first?.breakBefore == true)
    }
}
