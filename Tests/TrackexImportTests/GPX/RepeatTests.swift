import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

@Suite struct RepeatTests {
    @Test func importingTwiceAddsNoCopyAndNothingInsideTheZone() async throws {
        let store = try PhoneStore.inMemory()
        let lat300 = 10 + 300 / Contract.earthRadiusMetres * 180 / .pi
        let zone = ZoneCircle(centre: Coordinate(latitude: lat300, longitude: -30), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Test", circle: zone))
        let importer = GPXImporter(sink: store.pointSink)
        let data = try gpxFixture("repeat-walk-1.1.gpx")

        let first = try await importer.importFile(data, fileID: "walk")
        let afterFirst = try await store.pendingPoints()
        let second = try await importer.importFile(data, fileID: "walk")
        let afterSecond = try await store.pendingPoints()

        #expect(first.receipt.droppedInZone > 0)
        #expect(first.receipt.stored == afterFirst.count)
        #expect(second.receipt.stored == 0)
        #expect(second.receipt.duplicates > 0)
        #expect(afterSecond == afterFirst)
        #expect(afterSecond.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
    }
}
