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
                 latitude: c.latitude, longitude: c.longitude, altitude: 200, horizontalAccuracy: 5,
                 speed: 5, course: 90, source: .phone)
}

/// No fix inside a zone survives in the filter state that sinks persist (#89).
@Suite struct ZoneFilterInteriorStateTests {
    private let zone = ZoneCircle(centre: at(east: 0), radiusMetres: 100)

    @Test func enteringAZoneKeepsTheInteriorFixOutOfTheState() throws {
        var state = ZoneFilterState()
        let interior = pt(20, east: 30)
        _ = ZoneFilter().filter([pt(0, east: -300), pt(10, east: -200), interior], zones: [zone], state: &state)

        let raw = try #require(state.previousRaw)
        #expect(raw.coordinate != interior.coordinate)
        #expect(raw.coordinate == zone.centre)
        #expect(raw.timestamp == interior.timestamp)
        #expect(raw.altitude == nil && raw.speed < 0 && raw.course < 0 && raw.horizontalAccuracy < 0)
        #expect(state.previousRawInside)
        #expect(state.held == nil)
    }

    @Test func aReopenedCheckpointResumesOutsideWithABreak() throws {
        var state = ZoneFilterState()
        _ = ZoneFilter().filter([pt(0, east: -300), pt(10, east: -200), pt(20, east: 30)], zones: [zone], state: &state)
        let reopened = try JSONDecoder().decode(Point.self, from: JSONEncoder().encode(state.previousRaw))
        var resumed = ZoneFilterState(previousRaw: reopened, previousRawInside: state.previousRawInside)

        let out = ZoneFilter().filter([pt(30, east: 250), pt(40, east: 350)], zones: [zone], state: &resumed)
        let first = try #require(out.first)
        #expect(first.breakBefore)
        #expect(!ZoneSet(circles: [zone]).contains(first))
    }

    @Test func aSplitStreamMatchesTheWholeOneAcrossAZone() {
        let points = (0..<12).map { pt($0 * 10, east: -330 + Double($0) * 60) }
        let f = ZoneFilter()
        var whole = ZoneFilterState()
        let all = f.filter(points, zones: [zone], state: &whole) + f.finish(zones: [zone], state: &whole)
        for cut in 1..<points.count {
            var state = ZoneFilterState()
            let split = f.filter(Array(points[..<cut]), zones: [zone], state: &state)
                + f.filter(Array(points[cut...]), zones: [zone], state: &state) + f.finish(zones: [zone], state: &state)
            #expect(split == all, "cut at \(cut)")
        }
    }

    @Test func aZoneAddedLaterDropsTheHeldPointAndKeepsTheBreak() throws {
        var state = ZoneFilterState()
        _ = ZoneFilter().filter([pt(0, east: -300), pt(10, east: -200)], zones: [], state: &state)
        let held = try #require(state.held)
        let added = ZoneCircle(centre: at(east: -180), radiusMetres: 50)

        let clean = state.withoutInterior(zones: [added])
        #expect(clean.held == nil)
        #expect(clean.previousRaw?.coordinate == added.centre)
        #expect(clean.previousRaw?.coordinate != held.coordinate, "the hidden position is not carried over")
        #expect(clean.previousRawInside)
        #expect(clean.withoutInterior(zones: [added]) == clean)
        #expect(state.withoutInterior(zones: [zone]) == state)
        // Once that zone is removed its centre is not kept, but the break it owes is.
        #expect(clean.withoutInterior(zones: []) == ZoneFilterState(previousRaw: nil, previousRawInside: true))
    }
}

/// Two tracking stretches are never joined, also by a reader that filters across deliveries (round 2 medium).
@Suite struct ZoneFilterStretchTests {
    @Test func theFirstPointAfterAStretchEndsStartsANewSegment() throws {
        var state = ZoneFilterState()
        let f = ZoneFilter()
        _ = f.filter([pt(0, east: -300), pt(10, east: -280)], zones: [], state: &state)
        _ = f.finishStretch(zones: [], state: &state)
        let next = f.filter([pt(60, east: 300), pt(70, east: 320)], zones: [], state: &state)
            + f.finish(zones: [], state: &state)
        #expect(next.first?.breakBefore == true)
        #expect(next.dropFirst().allSatisfy { !$0.breakBefore })
    }
}
