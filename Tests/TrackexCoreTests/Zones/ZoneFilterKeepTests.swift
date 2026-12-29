import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func at(east: Double) -> Coordinate {
    Coordinate(latitude: 50, longitude: 10 + east / (metresPerDegree * cos(50 * Double.pi / 180)))
}

private func pt(_ seconds: Int, east: Double) -> Point {
    let c = at(east: east)
    return Point(timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(seconds)), utcOffsetMinutes: 0,
                 latitude: c.latitude, longitude: c.longitude, altitude: nil, horizontalAccuracy: 5,
                 speed: 5, course: 90, source: .phone)
}

/// `keep` after a withheld fix, whose position is gone before the next raw edge can be judged.
@Suite struct ZoneFilterKeepTests {
    private let zone = ZoneCircle(centre: at(east: 0), radiusMetres: 100)

    private func run(_ input: [Point], zones: [ZoneCircle], cut: Int = 0) -> [Point] {
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        return filter.filter(Array(input[..<cut]), zones: zones, state: &state)
            + filter.filter(Array(input[cut...]), zones: zones, state: &state)
            + filter.finish(zones: zones, state: &state)
    }

    /// The middle fix is 3 m outside with 5 m accuracy, so it is withheld. The last is 200 m from the rim: only
    /// the edge from the withheld fix passes near.
    @Test func bothClearEndsAroundAWithheldFixAreKept() {
        let input = [pt(0, east: 400), pt(10, east: 103), pt(20, east: 300)]
        let out = run(input, zones: [zone])
        #expect(out.map(\.timestamp) == [input[0].timestamp, input[2].timestamp])
        #expect(out.map(\.keep) == [true, true])
        #expect(out.map(\.breakBefore) == [false, true])
        for cut in 0...input.count {
            #expect(run(input, zones: [zone], cut: cut) == out, "cut at \(cut)")
        }

        var state = ZoneFilterState()
        _ = ZoneFilter().filter(Array(input[..<2]), zones: [zone], state: &state)
        #expect(state == ZoneFilterState(previousRaw: nil, previousRawInside: true), "no position is carried")
    }

    /// Controls: with nothing withheld, with no zone, or with no raw edge (`breakBefore`), a far point is not kept.
    @Test func aFarPointWithNoUnjudgedEdgeIsNotKept() {
        #expect(run([pt(0, east: 400), pt(20, east: 300)], zones: [zone]).map(\.keep) == [false, false])

        var broken = pt(20, east: 300)
        broken.breakBefore = true
        #expect(run([pt(10, east: 103), broken], zones: [zone]).map(\.keep) == [false])

        var owed = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        let filter = ZoneFilter()
        let out = filter.filter([pt(20, east: 300)], zones: [], state: &owed) + filter.finish(zones: [], state: &owed)
        #expect(out.map(\.keep) == [false])
    }
}
