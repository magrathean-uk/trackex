import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func at(east: Double) -> Coordinate {
    Coordinate(latitude: 50, longitude: 10 + east / (metresPerDegree * cos(50 * Double.pi / 180)))
}

private let zone = ZoneCircle(centre: at(east: 0), radiusMetres: 100)

private func pt(_ seconds: Int, east: Double, accuracy: Double = 5, source: PointSource = .phone) -> Point {
    let c = at(east: east)
    return Point(timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(seconds)), utcOffsetMinutes: 0,
                 latitude: c.latitude, longitude: c.longitude, altitude: nil, horizontalAccuracy: accuracy,
                 speed: 1, course: 0, source: source)
}

private func reloaded(_ state: ZoneFilterState) throws -> ZoneFilterState {
    func copy(_ point: Point?) throws -> Point? {
        try point.map { try JSONDecoder().decode(Point.self, from: JSONEncoder().encode($0)) }
    }
    return ZoneFilterState(previousRaw: try copy(state.previousRaw), previousRawInside: state.previousRawInside,
                           held: try copy(state.held))
}

/// A fix whose accuracy leaves open whether it is inside a zone is neither released nor kept (#164).
@Suite struct ZoneAccuracyTests {
    private let owed = ZoneFilterState(previousRaw: nil, previousRawInside: true)

    @Test(arguments: [PointSource.phone, .watch, .health, .gpx, .timeline, .overland])
    func aKnownAccuracyIsComparedWithTheRimForEverySource(source: PointSource) {
        let set = ZoneSet(circles: [zone])
        #expect(set.withholds(pt(0, east: 99, source: source)))
        #expect(set.withholds(pt(0, east: 101, source: source)))
        #expect(!set.withholds(pt(0, east: 106, source: source)))
        let gap = ZoneGeometry.distance(from: zone.centre, to: at(east: 130)) - 100
        #expect(!set.withholds(pt(0, east: 130, accuracy: gap - 0.01, source: source)))
        #expect(!set.withholds(pt(0, east: 130, accuracy: gap, source: source)), "touching the rim is clear")
        #expect(set.withholds(pt(0, east: 130, accuracy: gap + 0.01, source: source)))
    }

    @Test func unknownAccuracyIsExactOnlyWhereTheFormatHasNone() {
        let set = ZoneSet(circles: [zone])
        for source in [PointSource.gpx, .timeline, .overland] {
            #expect(!set.withholds(pt(0, east: 101, accuracy: -1, source: source)))
            #expect(set.withholds(pt(0, east: 99, accuracy: -1, source: source)))
        }
        for source in [PointSource.phone, .watch, .health] {
            #expect(set.withholds(pt(0, east: 5_000, accuracy: -1, source: source)))
            #expect(!ZoneSet(circles: []).withholds(pt(0, east: 5_000, accuracy: -1, source: source)))
        }
        var rim = pt(0, east: 101, source: .watch)
        rim.synthetic = true
        #expect(!set.withholds(rim), "a generated point is a position, not a measurement")
    }

    @Test(arguments: [99.0, 101.0, 106.0])
    func splitReloadAndFinishReleaseNoUncertainFix(east: Double) throws {
        let input = [pt(0, east: 130), pt(10, east: east), pt(20, east: 130)]
        let filter = ZoneFilter()
        var whole = ZoneFilterState()
        let out = filter.filter(input, zones: [zone], state: &whole) + filter.finish(zones: [zone], state: &whole)

        let set = ZoneSet(circles: [zone])
        #expect(out.allSatisfy { !set.withholds($0) })
        let real = out.filter { !$0.synthetic }
        if east == 106 {
            #expect(real == out && out.count == 3 && !out.contains(where: \.breakBefore))
        } else {
            #expect(real.map(\.timestamp) == [input[0].timestamp, input[2].timestamp])
            #expect(out.filter(\.breakBefore).count == 1 && out.first?.breakBefore == false)
        }
        for cut in 0...input.count {
            var state = ZoneFilterState()
            var split = filter.filter(Array(input[..<cut]), zones: [zone], state: &state)
            state = try reloaded(state)
            split += filter.filter(Array(input[cut...]), zones: [zone], state: &state)
            split += filter.finish(zones: [zone], state: &state)
            #expect(split == out, "cut at \(cut)")
        }
    }

    @Test(arguments: [99.0, 101.0])
    func theSavedStateHoldsNothingOfAWithheldFix(east: Double) {
        var state = ZoneFilterState()
        _ = ZoneFilter().filter([pt(0, east: 130), pt(10, east: east)], zones: [zone], state: &state)
        #expect(state.held == nil && state.previousRawInside)
        #expect(state.previousRaw.map { $0.coordinate == zone.centre } ?? true)
    }

    /// An interruption right after the withheld fix: finishing the stream must not lose the break.
    @Test func theBreakSurvivesFinishStraightAfterAnUncertainFix() throws {
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        var out = filter.filter([pt(0, east: 130), pt(10, east: 101)], zones: [zone], state: &state)
        out += filter.finish(zones: [zone], state: &state)
        #expect(out.map(\.timestamp) == [pt(0, east: 130).timestamp])
        #expect(state == owed)
        #expect(filter.finish(zones: [zone], state: &state).isEmpty && state == owed)
        state = try reloaded(state)
        let next = filter.filter([pt(20, east: 130)], zones: [zone], state: &state) + filter.finish(zones: [zone], state: &state)
        #expect(next.map(\.breakBefore) == [true])
    }

    /// A checkpoint an older build saved, restored under this rule.
    @Test func aRestoredCheckpointDropsAnUncertainPosition() {
        let uncertain = pt(10, east: 101)
        let saved = ZoneFilterState(previousRaw: uncertain, held: uncertain)
        #expect(saved.withoutInterior(zones: [zone]) == owed)
        let filter = ZoneFilter()
        var finished = saved
        #expect(filter.finish(zones: [zone], state: &finished).isEmpty && finished == owed)
        var continued = saved
        let out = filter.filter([pt(20, east: 130)], zones: [zone], state: &continued)
            + filter.finish(zones: [zone], state: &continued)
        #expect(out.map(\.timestamp) == [pt(20, east: 130).timestamp])
        #expect(out.map(\.breakBefore) == [true])
    }

    @Test func leavingThroughAnUncertainFixStillGetsTheRimPointAndBreak() {
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        let out = filter.filter([pt(0, east: 0), pt(10, east: 101), pt(20, east: 200)], zones: [zone], state: &state)
            + filter.finish(zones: [zone], state: &state)
        #expect(out.map(\.synthetic) == [true, false])
        #expect(out.map(\.breakBefore) == [true, false])
    }
}
