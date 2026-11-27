import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

/// `east` metres from (lat 10, lon 179.9995), longitude brought into -180...180.
private func across(_ seconds: TimeInterval, east: Double) -> Point {
    var lon = 179.9995 + east / (metresPerDegree * cos(10 * Double.pi / 180))
    if lon > 180 { lon -= 360 }
    return Point(
        timestamp: Date(timeIntervalSince1970: noonDay1 + seconds), utcOffsetMinutes: 0, latitude: 10, longitude: lon,
        altitude: 0, horizontalAccuracy: 5, speed: 5, course: 90, source: .phone)
}

/// Recording and area deletion on the phone treat a zone over the antimeridian as one circle (#90).
@Suite struct ZoneWrapStoreTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: 179.9995), radiusMetres: 150)

    @Test func interiorFixesOnTheFarSideNeverReachUpload() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Wrap", circle: zone))
        let points = (0..<11).map { across(Double($0) * 10, east: -500 + Double($0) * 100) }
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)

        let pending = try await store.pendingPoints()
        #expect(!pending.isEmpty)
        #expect(pending.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
    }

    @Test func anAreaDeleteRemovesPointsOnTheFarSide() async throws {
        let store = try PhoneStore.inMemory()
        let points = (0..<11).map { across(Double($0) * 10, east: -500 + Double($0) * 100) }
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)

        _ = try await store.deleteLocally(.area(zone))
        let left = try await store.pendingPoints()
        #expect(left.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(left.contains { $0.longitude < 0 })
        #expect(left.count == points.count - points.filter { ZoneSet(circles: [zone]).contains($0) }.count)
    }
}
