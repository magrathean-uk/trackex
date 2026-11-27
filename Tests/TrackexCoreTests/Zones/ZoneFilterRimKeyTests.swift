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
}
