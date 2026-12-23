import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// Points still outside any batch when an area is deleted reach the hub after it ran the deletion, and the hub keeps
/// no circle, so the breaks and `keep` flags the deletion asks for go out with them.
@Suite struct WaitingUploadPurgeTests {
    private let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 20)

    private func store() throws -> PhoneStore {
        try PhoneStore.inMemory(clock: TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400)).function)
    }

    private func deleteArea(_ store: PhoneStore) async throws {
        let ticket = try await store.deleteLocally(.area(area))
        #expect(ticket.localDeleted == 0, "no fix lies inside")
        try await store.markInFlight(ticket.id.rawValue)
        try await store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 0)
    }

    @Test(arguments: [PointOrigin.phone, .gpx(routeID: "file")])
    func aWaitingEdgeAcrossADeletedAreaIsSentBroken(origin: PointOrigin) async throws {
        let store = try store()
        let route = [(0.0, 0.0), (10, 300), (20, 600)].map { makePoint($0, metresNorth: $1, source: origin.source) }
        _ = try await store.pointSink.commit(route, origin: origin, endOfStream: true)
        try await deleteArea(store)

        let batch = try #require(try await store.formBatch())
        let sent = try await store.batchPoints(batch.id)
        #expect(sent.map(\.timestamp) == route.map(\.timestamp))
        #expect(sent.map(\.breakBefore) == [false, true, false], "only the edge through the area")
        #expect(sent.map(\.keep) == [true, true, false], "no simplified line may cut into the area either")
    }

    @Test func aPointTheHubHoldsIsSentAgainBrokenWhenAnEarlierOneLandsAfterTheDeletion() async throws {
        let store = try store()
        let later = makePoint(20, metresNorth: 300)
        _ = try await store.pointSink.commit([later], origin: .phone, endOfStream: true)
        let first = try #require(try await store.formBatch())
        try await store.markInFlight(first.id)
        try await store.acknowledgeBatch(first.id)
        let earlier = makePoint(0)
        _ = try await store.pointSink.commit([earlier], origin: .phone, endOfStream: true)
        try await deleteArea(store)

        let second = try #require(try await store.formBatch())
        try await store.markInFlight(second.id)
        let sent = try store.withCurrentBatch(second.id) { $0.map(\.timestamp) }
        #expect(sent == [earlier.timestamp])
        try await store.acknowledgeBatch(second.id)

        let third = try #require(try await store.formBatch())
        let again = try await store.batchPoints(third.id)
        #expect(again.map(\.timestamp) == [later.timestamp])
        #expect(again.first?.breakBefore == true)
    }
}
