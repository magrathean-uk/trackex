import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

/// A coordinate `east` metres east of (lat 50, lon 10), exact in the contract projection.
private func at(east: Double, north: Double = 0) -> Coordinate {
    let lon = 10 + east / (metresPerDegree * cos(50 * Double.pi / 180))
    return Coordinate(latitude: 50 + north / metresPerDegree, longitude: lon)
}

private func circle(east: Double, radius: Double) -> ZoneCircle {
    ZoneCircle(centre: at(east: east), radiusMetres: radius)
}

@Suite struct ZoneSetTests {
    @Test func containsInsideOutsideAndRim() {
        let z = ZoneSet(circles: [circle(east: 0, radius: 150)])
        #expect(z.contains(at(east: 149.9)))
        #expect(!z.contains(at(east: 150.1)))
        #expect(z.contains(at(east: 0)))
        #expect(!ZoneSet(circles: []).contains(at(east: 0)))
    }

    @Test func overlappingCirclesUnion() {
        let z = ZoneSet(circles: [circle(east: 0, radius: 100), circle(east: 150, radius: 100)])
        #expect(z.contains(at(east: 50)) && z.contains(at(east: 100)) && z.contains(at(east: 240)))
        #expect(!z.contains(at(east: 260)) && !z.contains(at(east: -101)))
        #expect(!z.contains(at(east: 125, north: 120)))
    }

    @Test func distanceToEdgeOutsideIsNearestGap() throws {
        let z = ZoneSet(circles: [circle(east: 0, radius: 100), circle(east: 1000, radius: 200)])
        let d = try #require(z.distanceToEdge(at(east: 500)))
        #expect(abs(d - 300) < 0.01)
        let e = try #require(z.distanceToEdge(at(east: -150)))
        #expect(abs(e - 50) < 0.01)
    }

    @Test func distanceToEdgeInsideIsNegativeDepth() throws {
        let z = ZoneSet(circles: [circle(east: 0, radius: 100), circle(east: 150, radius: 100)])
        let d = try #require(z.distanceToEdge(at(east: 20)))
        #expect(abs(d - -80) < 0.01) // deepest circle wins: 20 m from the first centre
        let both = try #require(z.distanceToEdge(at(east: 75)))
        #expect(abs(both - -25) < 0.01)
        #expect(ZoneSet(circles: []).distanceToEdge(at(east: 0)) == nil)
    }

    @Test func radiusIsClampedAndDefaultIs150() {
        let z = ZoneSet(circles: [circle(east: 0, radius: 1), circle(east: 0, radius: 99_999), circle(east: 0, radius: .nan)])
        #expect(z.circles.map(\.radiusMetres) == [10, 5000, 150])
        #expect(ZoneSet.defaultRadiusMetres == 150)
        #expect(ZoneSet(circles: [circle(east: 0, radius: 10)]).contains(at(east: 9.9)))
        #expect(!ZoneSet(circles: [circle(east: 0, radius: 10)]).contains(at(east: 10.1)))
    }

    @Test func containsPointUsesItsCoordinate() {
        let z = ZoneSet(circles: [circle(east: 0, radius: 150)])
        let p = Point(timestamp: Date(epochMilliseconds: 0), utcOffsetMinutes: 0, latitude: at(east: 10).latitude,
                      longitude: at(east: 10).longitude, altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: .phone)
        #expect(z.contains(p) && z.distanceToEdge(p) != nil)
    }
}
