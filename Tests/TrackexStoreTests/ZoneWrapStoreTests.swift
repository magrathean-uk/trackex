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

    /// Eleven fixes, one every 10 s and 100 m, from 500 m west of the centre to 500 m east of it.
    private let route = (0..<11).map { across(Double($0) * 10, east: -500 + Double($0) * 100) }
    /// Worked out from the metres above, not by asking the code under test: the fixes at -100, 0 and 100 m
    /// (40, 50 and 60 s) are within 150 m of the centre.
    private let outsideTimes = [0.0, 10, 20, 30, 70, 80, 90, 100].map { Date(timeIntervalSince1970: noonDay1 + $0) }

    @Test func interiorFixesOnTheFarSideNeverReachUpload() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Wrap", circle: zone))
        _ = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)

        let pending = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        let raw = pending.filter { !$0.synthetic }
        #expect(raw.map(\.timestamp) == outsideTimes)
        #expect(raw.allSatisfy { !$0.breakBefore })

        // The rim points: the track leaves at -150 m and returns at +150 m, across the date line. The way out is timed
        // on the raw edge from -200 m (30 s) to -100 m (40 s): 35 s. The interior fix at 60 s is not retained, so the
        // way back is timed from the zone's centre at 60 s to +200 m (70 s): 67.5 s, not the 65 s of its position.
        let rims = pending.filter(\.synthetic)
        try #require(rims.count == 2)
        for (rim, seconds) in zip(rims, [35.0, 67.5]) {
            #expect(abs(rim.timestamp.timeIntervalSince1970 - noonDay1 - seconds) < 0.01)
        }
        #expect(rims[0].longitude > 0 && !rims[0].breakBefore)
        #expect(rims[1].longitude < 0 && rims[1].breakBefore, "no line across the zone on the far side")
    }

    /// The way back does not depend on where the last hidden fix was: moving it changes nothing that is uploaded.
    @Test func theHiddenPositionDoesNotShapeTheWayBack() async throws {
        var moved = route
        moved[6] = across(60, east: 20)
        var uploads: [[Point]] = []
        for input in [route, moved] {
            let store = try PhoneStore.inMemory()
            try await store.zoneStore.save(Zone(id: UUID(), name: "Wrap", circle: zone))
            _ = try await store.pointSink.commit(input, origin: .phone, endOfStream: true)
            uploads.append(try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp })
        }
        #expect(uploads[0].map(\.timestamp) == uploads[1].map(\.timestamp))
        #expect(uploads[0].map(\.coordinate) == uploads[1].map(\.coordinate))
    }

    /// With no hidden fix both ends of the raw edge are real, so both rim times come from their positions.
    @Test func aChordOverTheFarSideKeepsItsInterpolatedTimes() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Wrap", circle: zone))
        let outside = route.filter { outsideTimes.contains($0.timestamp) }
        _ = try await store.pointSink.commit(outside, origin: .phone, endOfStream: true)

        let rims = try await store.pendingPoints().filter(\.synthetic).sorted { $0.timestamp < $1.timestamp }
        try #require(rims.count == 2)
        for (rim, seconds) in zip(rims, [35.0, 65]) {
            #expect(abs(rim.timestamp.timeIntervalSince1970 - noonDay1 - seconds) < 0.01)
        }
        #expect(rims[0].longitude > 0 && rims[1].longitude < 0 && rims[1].breakBefore)
    }

    @Test func anAreaDeleteRemovesPointsOnTheFarSide() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(route, origin: .phone, endOfStream: true)

        _ = try await store.deleteLocally(.area(zone))
        let left = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        #expect(left.map(\.timestamp) == outsideTimes)
        #expect(left.allSatisfy { !$0.synthetic })
        #expect(left.map(\.breakBefore) == [false, false, false, false, true, false, false, false])
        #expect(left.filter { $0.longitude < 0 }.count == 4, "the fixes at 200 to 500 m lie across the date line")
    }
}
