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

    /// Gaps measured here, one per circle, as the control for the answers that stop early or keep no array.
    private func expectSameAsEveryGap(_ set: ZoneSet, _ coordinate: Coordinate, sourceLocation: SourceLocation = #_sourceLocation) {
        let gaps = set.circles.map { ZoneGeometry.distance(from: $0.centre, to: coordinate) - $0.radiusMetres }
        let negative = gaps.filter { $0 < 0 }
        let expected = negative.isEmpty ? gaps.min() : negative.min()
        #expect(set.contains(coordinate) == !negative.isEmpty, sourceLocation: sourceLocation)
        let actual = set.distanceToEdge(coordinate)
        // Bit patterns, so that NaN compares equal to NaN.
        #expect(actual?.bitPattern == expected?.bitPattern, "\(String(describing: actual))", sourceLocation: sourceLocation)
    }

    @Test func answersMatchEveryGapForEmptyRimOverlapClampedAndMalformedSets() {
        let malformed = ZoneCircle(centre: Coordinate(latitude: .nan, longitude: 10), radiusMetres: 100)
        let infinite = ZoneCircle(centre: Coordinate(latitude: 50, longitude: .infinity), radiusMetres: 100)
        let near = circle(east: 0, radius: 100), deep = circle(east: 40, radius: 300), far = circle(east: 1000, radius: 200)
        let sets = [
            [], [near], [near, deep, far], [far, deep, near], [near, near],
            [circle(east: 0, radius: 1), circle(east: 0, radius: 99_999), circle(east: 0, radius: .nan)],
            [malformed], [infinite], [malformed, near], [near, malformed], [malformed, far, near], [far, malformed, infinite]
        ]
        // The second coordinate is the rim of `near` to within rounding.
        let coordinates = [0, 100, 99.999, 100.001, 40, 500, 1000, 5000, -700].map { at(east: $0) }
            + [Coordinate(latitude: .nan, longitude: .nan)]
        for circles in sets {
            for coordinate in coordinates { expectSameAsEveryGap(ZoneSet(circles: circles), coordinate) }
        }
    }

    /// A malformed first circle makes the plain minimum NaN; the negative gap of a later circle must still win.
    @Test func aNegativeGapWinsOverAMalformedFirstCircle() throws {
        let malformed = ZoneCircle(centre: Coordinate(latitude: .nan, longitude: 10), radiusMetres: 100)
        let d = try #require(ZoneSet(circles: [malformed, circle(east: 0, radius: 100)]).distanceToEdge(at(east: 20)))
        #expect(abs(d - -80) < 0.01)
    }

    @Test func containmentStopsAtTheFirstContainingCircle() {
        let set = ZoneSet(circles: (0..<32).map { circle(east: Double($0) * 1000, radius: 100) })
        func check(east: Double, inside: Bool, calls expected: Int, sourceLocation: SourceLocation = #_sourceLocation) {
            var calls = 0
            let result = set.contains(at(east: east)) {
                calls += 1
                return ZoneGeometry.distance(from: $0, to: $1)
            }
            #expect(result == inside, sourceLocation: sourceLocation)
            #expect(calls == expected, sourceLocation: sourceLocation)
        }
        check(east: 0, inside: true, calls: 1)
        check(east: 31_000, inside: true, calls: 32)
        check(east: 500, inside: false, calls: 32)
    }
}
