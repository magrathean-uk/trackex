import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// A break carried by a point whose key is already stored lands on the stored row (round 2 medium on #93).
@Suite struct StoredBreakKeyTests {
    @Test func aBreakOnADuplicateKeyMarksTheStoredPoint() async throws {
        let store = try PhoneStore.inMemory()
        let shared = makePoint(20, metresNorth: 900, source: .gpx)
        _ = try await store.pointSink.commit(
            [makePoint(10, metresNorth: 880, source: .gpx), shared], origin: .gpx(routeID: "a#0"), endOfStream: true)
        #expect(try await store.pendingPoints().first { $0.timestamp == shared.timestamp }?.breakBefore == false)

        var broken = shared
        broken.breakBefore = true
        let receipt = try await store.pointSink.commit(
            [makePoint(15, metresNorth: 0, source: .gpx), broken], origin: .gpx(routeID: "b#0"), endOfStream: true)
        #expect(receipt.duplicates == 1)
        #expect(try await store.pendingPoints().first { $0.timestamp == shared.timestamp }?.breakBefore == true)
    }
}
