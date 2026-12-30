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
    @Test func radiusIsClampedAndDefaultIs150() {
        let z = ZoneSet(circles: [circle(east: 0, radius: 1), circle(east: 0, radius: 99_999), circle(east: 0, radius: .nan)])
        #expect(z.circles.map(\.radiusMetres) == [10, 5000, 150])
        #expect(ZoneSet.defaultRadiusMetres == 150)
        #expect(ZoneSet(circles: [circle(east: 0, radius: 10)]).contains(at(east: 9.9)))
        #expect(!ZoneSet(circles: [circle(east: 0, radius: 10)]).contains(at(east: 10.1)))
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
}
