import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func pt(_ milliseconds: Int64, east: Double) -> Point {
    Point(timestamp: Date(epochMilliseconds: 1_800_000_000_000 + milliseconds), utcOffsetMinutes: 0,
          latitude: 50, longitude: 10 + east / (metresPerDegree * cos(50 * Double.pi / 180)), altitude: nil,
          horizontalAccuracy: 5, speed: 5, course: 90, source: .gpx)
}

/// What a sink keeps: the first point of each (millisecond, source) key.
private func stored(_ points: [Point]) -> [Point] {
    var seen: Set<String> = []
    return points.filter { seen.insert("\($0.timestamp.epochMilliseconds)-\($0.source)").inserted }
}

/// Two rim points on one millisecond keep the break between them (#93).
@Suite struct ZoneFilterRimKeyTests {
    @Test func rimPointsSharingAMillisecondKeepTheBreakAfterStorage() {
        let zone = ZoneCircle(centre: Coordinate(latitude: 50, longitude: 10), radiusMetres: 100)
        var state = ZoneFilterState()
        let f = ZoneFilter()
        // A 1 km edge walked in 2 ms: both rim points round to the middle millisecond.
        let out = f.filter([pt(0, east: -500), pt(2, east: 500)], zones: [zone], state: &state)
            + f.finish(zones: [zone], state: &state)
        let kept = stored(out)
        let exit = kept.firstIndex { $0.synthetic && !$0.breakBefore }
        #expect(exit != nil)
        #expect(kept.dropFirst((exit ?? 0) + 1).first?.breakBefore == true)
        #expect(kept.count == out.count)
    }

    private let zone = ZoneCircle(centre: Coordinate(latitude: 50, longitude: 10), radiusMetres: 100)

    /// A re-entry point that rounds to the real fix's millisecond gives way to it; the fix carries the break.
    @Test func aRealEndpointWinsOverARimPointWithItsKey() {
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        let out = filter.filter([pt(0, east: -500), pt(10, east: 106)], zones: [zone], state: &state)
            + filter.finish(zones: [zone], state: &state)
        let last = stored(out).last
        #expect(last?.timestamp == pt(10, east: 106).timestamp)
        #expect(last?.synthetic == false && last?.breakBefore == true)
        #expect(stored(out) == out)
    }

    /// Whole, split, reloaded and retried deliveries store the same rows, with 101 ms and 102 ms among the keys.
    @Test(arguments: [1, 2, 100] as [Int64])
    func splitDeliveriesShareNoKeyAndKeepTheBreak(step: Int64) throws {
        let input = [pt(100, east: -500), pt(100 + step, east: 0), pt(100 + 2 * step, east: 500)]
        let filter = ZoneFilter()
        var whole = ZoneFilterState()
        let out = filter.filter(input, zones: [zone], state: &whole) + filter.finish(zones: [zone], state: &whole)
        #expect(stored(out) == out)
        #expect(out.last?.synthetic == false)
        #expect(out.filter(\.breakBefore).count == 1)

        for cut in 0...input.count {
            var state = ZoneFilterState()
            let first = filter.filter(Array(input[..<cut]), zones: [zone], state: &state)
                + filter.finishDelivery(zones: [zone], state: &state)
            let saved = ZoneFilterState(
                previousRaw: try state.previousRaw.map { try JSONDecoder().decode(Point.self, from: JSONEncoder().encode($0)) },
                previousRawInside: state.previousRawInside, held: state.held)
            var once = saved
            var again = saved
            let second = filter.filter(Array(input[cut...]), zones: [zone], state: &once)
                + filter.finish(zones: [zone], state: &once)
            let retry = filter.filter(Array(input[cut...]), zones: [zone], state: &again)
                + filter.finish(zones: [zone], state: &again)
            #expect(retry == second, "cut at \(cut)")
            #expect(stored(first + second) == first + second, "a key is used twice, cut at \(cut)")
            #expect((first + second).map(\.timestamp) == out.map(\.timestamp), "cut at \(cut)")
            #expect((first + second).map(\.breakBefore) == out.map(\.breakBefore), "cut at \(cut)")
        }
    }

    /// The clock went back between the two fixes: no rim time lies between them, and the break is kept.
    @Test func aClockRollbackAcrossAZoneKeepsTheBreakWithoutRimPoints() {
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        let out = filter.filter([pt(1_000, east: -500), pt(500, east: 500)], zones: [zone], state: &state)
            + filter.finish(zones: [zone], state: &state)
        #expect(out.map(\.synthetic) == [false, false])
        #expect(out.map(\.breakBefore) == [false, true])
    }
}
