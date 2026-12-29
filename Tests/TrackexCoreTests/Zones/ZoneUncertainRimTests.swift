import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func at(east: Double, north: Double = 0) -> Coordinate {
    Coordinate(latitude: 50 + north / metresPerDegree,
               longitude: 10 + east / (metresPerDegree * cos(50 * Double.pi / 180)))
}

private func pt(_ seconds: Int, east: Double) -> Point {
    let c = at(east: east)
    return Point(timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(seconds)), utcOffsetMinutes: 0,
                 latitude: c.latitude, longitude: c.longitude, altitude: nil, horizontalAccuracy: 5,
                 speed: 5, course: 90, source: .phone)
}

/// Rim points stay outside every zone, also one the raw edge only grazes (#164).
@Suite struct ZoneUncertainRimTests {
    private let main = ZoneCircle(centre: at(east: 0), radiusMetres: 100)
    /// Holds the western rim point of `main` by 3 cm, too shallow for the edge to count as crossing it.
    private let grazing = ZoneCircle(centre: at(east: -100, north: 99.97), radiusMetres: 100)

    @Test(arguments: [false, true], [false, true])
    func rimPointsClearTheWholeUnion(eastbound: Bool, grazingFirst: Bool) {
        let zones = grazingFirst ? [grazing, main] : [main, grazing]
        let ends: [Double] = eastbound ? [-300, 300] : [300, -300]
        // A far fix before, and one near the zone after: controls that must pass unchanged.
        let input = [pt(0, east: ends[0] * 2), pt(10, east: ends[0]), pt(20, east: ends[1]), pt(30, east: ends[1] * 0.5)]
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        let out = filter.filter(input, zones: zones, state: &state) + filter.finish(zones: zones, state: &state)

        let set = ZoneSet(circles: zones)
        #expect(out.filter(\.synthetic).count == 2)
        #expect(out.allSatisfy { !set.contains($0) })
        #expect(out.filter(\.breakBefore).count == 1)
        #expect(out.filter { !$0.synthetic }.map(\.coordinate) == input.map(\.coordinate))
        for cut in 0...input.count {
            var split = ZoneFilterState()
            let parts = filter.filter(Array(input[..<cut]), zones: zones, state: &split)
                + filter.filter(Array(input[cut...]), zones: zones, state: &split)
                + filter.finish(zones: zones, state: &split)
            #expect(parts == out, "cut at \(cut)")
        }
    }

    /// No place outside every zone for the points between two neighbouring zones: they are left out and the
    /// break stays. A wide third zone grazes the edge over the whole space between them.
    @Test func withoutAValidRimTheBreakIsKept() {
        let before = ZoneCircle(centre: at(east: -155), radiusMetres: 50)
        let wide = ZoneCircle(centre: at(east: -100, north: 4_999.97), radiusMetres: 5_000)
        let zones = [main, before, wide]
        let input = [pt(0, east: -400), pt(10, east: 300)]
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        let out = filter.filter(input, zones: zones, state: &state) + filter.finish(zones: zones, state: &state)
        #expect(out.map(\.synthetic) == [false, true, true, false])
        #expect(out.map(\.breakBefore) == [false, false, true, false])
        #expect(out.allSatisfy { !ZoneSet(circles: zones).contains($0) })
    }
}
