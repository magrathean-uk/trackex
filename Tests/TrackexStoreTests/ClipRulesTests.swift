import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// Zones, deletions and the rules revision are read together and their changes observed (round 2 blockers 5, 6).
@Suite struct ClipRulesTests {
    @Test func aZoneSaveMovesTheRevisionReadWithTheZones() async throws {
        let store = try PhoneStore.inMemory()
        let before = try await store.clipRules()
        #expect(before.circles.isEmpty)
        let changes = store.rulesRevisionUpdates()
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() == before.revision)

        let zone = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 150)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: zone))
        let after = try await store.clipRules()
        #expect(after.circles == [zone])
        #expect(after.revision > before.revision)
        #expect(await iterator.next() == after.revision)
    }
}
