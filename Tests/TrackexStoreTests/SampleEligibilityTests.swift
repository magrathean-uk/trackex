import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// Sample data (item 12G) may be entered only on a store that never recorded anything.
@Suite struct SampleEligibilityTests {
    @Test func aFreshStoreHoldsNothing() async throws {
        #expect(try await PhoneStore.inMemory().holdsNothingRecorded())
    }

    @Test func anyPointOrQueuedUploadCounts() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        #expect(try await store.holdsNothingRecorded() == false)
    }

    @Test func aZoneCounts() async throws {
        let store = try PhoneStore.inMemory()
        let centre = Coordinate(latitude: baseLat, longitude: baseLon)
        try await store.zoneStore.save(Zone(id: UUID(), name: "A", circle: ZoneCircle(centre: centre, radiusMetres: 150)))
        #expect(try await store.holdsNothingRecorded() == false)
    }
}
