import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

/// A coordinate `east`/`north` metres from (lat 50, lon 10), exact in the contract projection.
private func at(east: Double, north: Double = 0) -> Coordinate {
    Coordinate(latitude: 50 + north / metresPerDegree,
               longitude: 10 + east / (metresPerDegree * cos(50 * Double.pi / 180)))
}

private func circle(east: Double, north: Double = 0, radius: Double) -> ZoneCircle {
    ZoneCircle(centre: at(east: east, north: north), radiusMetres: radius)
}

private func pt(_ seconds: Int, east: Double, north: Double = 0) -> Point {
    let c = at(east: east, north: north)
    return Point(timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(seconds)), utcOffsetMinutes: 60,
                 latitude: c.latitude, longitude: c.longitude, altitude: 200, horizontalAccuracy: 5,
                 speed: 5, course: 90, source: .phone)
}

private func run(_ points: [Point], _ zones: [ZoneCircle]) -> [Point] {
    var state = ZoneFilterState()
    let f = ZoneFilter()
    return f.filter(points, zones: zones, state: &state) + f.finish(zones: zones, state: &state)
}

private func gap(_ c: Coordinate, _ z: ZoneCircle) -> Double {
    Geo.planarDistance(from: z.centre, to: c) - z.radiusMetres
}

private func edgeGap(_ a: Coordinate, _ b: Coordinate, _ z: ZoneCircle) -> Double {
    let lat0 = z.centre.latitude * .pi / 180
    func xy(_ c: Coordinate) -> (Double, Double) {
        (Contract.earthRadiusMetres * cos(lat0) * (c.longitude - z.centre.longitude) * .pi / 180,
         Contract.earthRadiusMetres * (c.latitude - z.centre.latitude) * .pi / 180)
    }
    let (ax, ay) = xy(a)
    let (bx, by) = xy(b)
    let dx = bx - ax
    let dy = by - ay
    let l2 = dx * dx + dy * dy
    let t = l2 > 0 ? min(max(-(ax * dx + ay * dy) / l2, 0), 1) : 0
    return hypot(ax + t * dx, ay + t * dy) - z.radiusMetres
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct ZoneFilterTests {
    private let zone = circle(east: 0, radius: 100)

    @Test func aRawRimVertexStartsTheOutsideFragment() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/overland/valid/overland-batch--minimal-and-unknown-properties.json"))
        let centre = try #require(try OverlandCodec.decodePoints(data).first)
        let step = 1.0 / 1024
        var before = centre
        before.latitude -= 3 * step
        var rim = centre
        rim.latitude += step
        rim.timestamp += 10
        var after = rim
        after.latitude += step
        after.timestamp += 10

        let radius = Geo.planarDistance(from: centre.coordinate, to: rim.coordinate)
        let filterZone = ZoneCircle(centre: centre.coordinate, radiusMetres: radius)
        let filtered = run([before, rim, after], [filterZone])
        let keptRim = try #require(filtered.first { !$0.synthetic && $0.timestamp == rim.timestamp })
        let startsNewFragment = keptRim.breakBefore
        #expect(startsNewFragment)

        let clipRadius = (rim.latitude - centre.latitude) * metresPerDegree
        let clipZone = ZoneCircle(centre: centre.coordinate, radiusMetres: clipRadius)
        let clipped = CircleClip.outside([before.coordinate, rim.coordinate, after.coordinate], circle: clipZone)
        let keepsOutsideFragment = clipped.last == [rim.coordinate, after.coordinate]
        #expect(keepsOutsideFragment)
    }

    @Test func noZonesPassesEverythingThrough() {
        let input = [pt(0, east: 500), pt(10, east: 600)]
        #expect(run(input, []) == input)
    }

    @Test func crossingLeavesAndReentersWithEdgePoints() throws {
        // out, out(near), in, in, out: exit rim point, then re-entry rim point with a break.
        let out = run([pt(0, east: -400), pt(10, east: -250), pt(20, east: -50), pt(30, east: 50), pt(40, east: 150)], [zone])
        try #require(out.count == 5, "the indexing below needs every point")
        #expect(out.map(\.synthetic) == [false, false, true, true, false])
        #expect(out.map(\.breakBefore) == [false, false, false, true, false])
        #expect(out[2].timestamp.timeIntervalSince1970 - 1_800_000_000 > 10 && out[2].timestamp.timeIntervalSince1970 - 1_800_000_000 < 20)
        #expect(abs(gap(out[2].coordinate, zone)) < 1 && abs(gap(out[3].coordinate, zone)) < 1)
        #expect(out[2].keep && out[3].keep)
        #expect(out[0].keep == false)  // its raw edge stays 150 m from the rim
        #expect(out[1].keep && out[4].keep)
    }

    @Test func chordBetweenTwoOutsidePointsSplitsIntoEdgePoints() {
        let out = run([pt(0, east: -300, north: 20), pt(30, east: 300, north: 20)], [zone])
        #expect(out.count == 4)
        #expect(out.map(\.synthetic) == [false, true, true, false])
        #expect(out.map(\.breakBefore) == [false, false, true, false])
        #expect(out.allSatisfy { !(gap($0.coordinate, zone) < 0) })
        #expect(out.allSatisfy { $0.keep })
        #expect(out[1].timestamp < out[2].timestamp)
    }

    /// #12, #168: two outside fixes whose chord would cross the zone, at the gap limit and one millisecond over
    /// it, with and without an explicit break, whole or split between calls. At the limit the chord is clipped;
    /// over it, or across `breakBefore`, both raw fixes pass with no rim point and no line across.
    @Test(arguments: [600_000, 600_001], [(false, false), (false, true), (true, false), (true, true)])
    func zoneFilterBreakNoRimPointsAcrossASegmentBreakOrAGap(milliseconds: Int, variant: (Bool, Bool)) throws {
        let (explicitBreak, splitCalls) = variant
        let first = pt(0, east: -300, north: 20)
        var second = pt(0, east: 300, north: 20)
        second.timestamp = first.timestamp.addingTimeInterval(Double(milliseconds) / 1000)
        second.breakBefore = explicitBreak
        try #require(second.timestamp.epochMilliseconds - first.timestamp.epochMilliseconds == Int64(milliseconds))
        let input = [first, second]
        var out: [Point]
        if splitCalls {
            var state = ZoneFilterState()
            let f = ZoneFilter()
            out = f.filter([first], zones: [zone], state: &state)
            out += f.filter([second], zones: [zone], state: &state)
            out += f.finish(zones: [zone], state: &state)
        } else {
            out = run(input, [zone])
        }
        if explicitBreak || milliseconds > 600_000 {
            #expect(out.map(\.timestamp) == input.map(\.timestamp))
            #expect(out.map(\.synthetic) == [false, false])
            #expect(out.map(\.breakBefore) == [false, explicitBreak])
            #expect(RouteSegments.split(out).allSatisfy { $0.count == 1 }, "no line across the discontinuity")
        } else {
            #expect(out.map(\.synthetic) == [false, true, true, false], "rim points are made across the chord")
            #expect(out.map(\.breakBefore) == [false, false, true, false])
        }
    }

    @Test func zoneFilterBreakOnAHiddenFixPassesToTheNextOneEmitted() {
        var hidden = pt(30, east: 0, north: 0)
        hidden.breakBefore = true
        let out = run([pt(0, east: -300, north: 20), hidden, pt(60, east: 300, north: 20)], [zone])
        #expect(out.first?.breakBefore == false)
        #expect(out.count >= 2 && out[1].breakBefore, "the first point after the hidden break starts a segment")
    }

    /// #168: a 600 m chord whose ends are far from the 100 m circle. Its middle passes 50 m outside (within the
    /// 60 m keep margin, so both ends are kept although nothing crosses) or 61 m outside (neither is).
    @Test(arguments: [(150.0, true), (161.0, false)])
    func aLongEdgePassingNearAZoneKeepsBothEnds(north: Double, kept: Bool) {
        let input = [pt(0, east: -300, north: north), pt(30, east: 300, north: north)]
        #expect(input.allSatisfy { gap($0.coordinate, zone) > Contract.keepMarginMetres }, "the ends alone are not near")
        let out = run(input, [zone])
        #expect(out.map(\.timestamp) == input.map(\.timestamp))
        #expect(out.allSatisfy { !$0.synthetic && !$0.breakBefore })
        #expect(out.map(\.keep) == [kept, kept])
    }

    @Test func farAwayChordIsNotSplitNorKept() {
        let out = run([pt(0, east: -300, north: 300), pt(30, east: 300, north: 300)], [zone])
        #expect(out.count == 2 && out.allSatisfy { !$0.keep && !$0.synthetic })
    }

    @Test func overlappingZonesGiveOneUnionCrossing() {
        let zones = [circle(east: 0, radius: 100), circle(east: 150, radius: 100)]
        let out = run([pt(0, east: -300), pt(60, east: 450)], zones)
        #expect(out.count == 4)
        #expect(out.map(\.synthetic) == [false, true, true, false])
        for p in out { #expect(!zones.contains { gap(p.coordinate, $0) < 0 }) }
        #expect(abs(Geo.planarDistance(from: zones[0].centre, to: out[1].coordinate) - 100) < 1)
        #expect(abs(Geo.planarDistance(from: zones[1].centre, to: out[2].coordinate) - 100) < 1)
    }

    @Test func startInsideEmitsOnlyReentryWithBreak() {
        let out = run([pt(0, east: 20), pt(10, east: 60), pt(20, east: 200), pt(30, east: 400)], [zone])
        #expect(out.count == 3)
        #expect(out[0].synthetic && out[0].breakBefore && out[0].keep)
        #expect(out[1].keep && !out[1].breakBefore)
        #expect(out[2].keep == false)
    }

    @Test func endInsideEmitsOnlyExit() {
        let out = run([pt(0, east: 400), pt(10, east: 200), pt(20, east: 60)], [zone])
        #expect(out.count == 3)
        #expect(out.map(\.synthetic) == [false, false, true])
        #expect(out[2].breakBefore == false)
        #expect(out[1].keep)
    }

    @Test func allInsideYieldsNothingAndOldKeepSurvives() {
        #expect(run([pt(0, east: 10), pt(5, east: 20)], [zone]).isEmpty)
        var p = pt(0, east: 900)
        p.keep = true
        #expect(run([p], [zone]) == [p])
    }

    @Test func splitInputGivesTheSameOutputAtEveryCut() {
        let input = [pt(0, east: -400), pt(10, east: -150), pt(20, east: -50), pt(30, east: 50),
                     pt(40, east: 150), pt(50, east: 600, north: 10), pt(60, east: -300, north: 20)]
        let f = ZoneFilter()
        let whole = run(input, [zone])
        for cut in 0...input.count {
            var state = ZoneFilterState()
            let out = f.filter(Array(input[..<cut]), zones: [zone], state: &state)
                + f.filter(Array(input[cut...]), zones: [zone], state: &state)
                + f.finish(zones: [zone], state: &state)
            #expect(out == whole, "cut at \(cut)")
        }
    }

    /// COR-5: a zone added between two calls must not let the point held under the old zones through.
    @Test func zoneAddedAfterTheHeldPointDropsIt() {
        let f = ZoneFilter()
        var state = ZoneFilterState()
        let first = f.filter([pt(0, east: 0), pt(10, east: 100)], zones: [], state: &state)
        #expect(first.map(\.timestamp) == [pt(0, east: 0).timestamp], "the last point waits")
        let added = circle(east: 100, radius: 30)
        let second = f.filter([pt(20, east: 300)], zones: [added], state: &state) + f.finish(zones: [added], state: &state)
        #expect(!second.contains { gap($0.coordinate, added) < 0 }, "no stored point lies inside the new zone")
        #expect(second.first?.synthetic == true && second.first?.breakBefore == true,
                "the track starts again at the new zone's rim with a break")
        #expect(second.last?.timestamp == pt(20, east: 300).timestamp)
    }

    /// COR-5 review: the end-of-stream commit judges the held point against the current zones too.
    @Test func finishDropsAHeldPointInsideAZoneAddedSince() {
        let f = ZoneFilter()
        var state = ZoneFilterState()
        let first = f.filter([pt(0, east: 0), pt(10, east: 100)], zones: [], state: &state)
        #expect(first.map(\.timestamp) == [pt(0, east: 0).timestamp], "the last point waits")
        let added = circle(east: 100, radius: 30)
        #expect(f.finish(zones: [added], state: &state).isEmpty, "the held point now lies inside a zone")
    }

    /// COR-5 review: a point hidden by zone A, then A removed while the next edge enters zone B. The
    /// first point emitted after the hidden one must still carry the break.
    @Test func removingTheZoneOfAHiddenPointKeepsTheBreakWhenAnotherZoneHidesTheNextEdge() {
        let f = ZoneFilter()
        var state = ZoneFilterState()
        let zoneA = circle(east: 100, radius: 30), zoneB = circle(east: 300, radius: 30)
        let first = f.filter([pt(0, east: 0), pt(10, east: 100)], zones: [zoneA, zoneB], state: &state)
        #expect(first.last?.synthetic == true, "the track stops at A's rim")
        let second = f.filter([pt(20, east: 400)], zones: [zoneB], state: &state)
        #expect(!second.isEmpty)
        #expect(second.first?.breakBefore == true, "a hidden point lies between A's rim and the next emitted point")
        #expect(second.allSatisfy { gap($0.coordinate, zoneB) >= 0 })
    }

    @Test func finishStartsAFreshStream() {
        let f = ZoneFilter()
        var state = ZoneFilterState()
        _ = f.filter([pt(0, east: -300)], zones: [zone], state: &state)
        #expect(f.finish(zones: [zone], state: &state).count == 1)
        #expect(state == ZoneFilterState())
        // No raw edge is drawn across the finish, so the next point is not split against the old one.
        #expect(f.filter([pt(100, east: 300)], zones: [zone], state: &state).isEmpty)
        #expect(f.finish(zones: [zone], state: &state).count == 1)
    }

    @Test func randomTracksAndZonesHoldTheInvariants() {
        var rng = SplitMix(state: 42)
        let f = ZoneFilter()
        var vertexOfNearEdge = 0
        for round in 0..<400 {
            let zones = (0..<Int.random(in: 1...4, using: &rng)).map { _ in
                circle(east: Double.random(in: -300...300, using: &rng), north: Double.random(in: -300...300, using: &rng),
                       radius: Double.random(in: 10...200, using: &rng))
            }
            var e = Double.random(in: -500...500, using: &rng)
            var n = Double.random(in: -500...500, using: &rng)
            var input: [Point] = []
            for i in 0..<Int.random(in: 1...40, using: &rng) {
                e += Double.random(in: -250...250, using: &rng)
                n += Double.random(in: -250...250, using: &rng)
                input.append(pt(i * 10, east: e, north: n))
            }
            let out = run(input, zones)
            for (i, p) in out.enumerated() {
                #expect(!zones.contains { gap(p.coordinate, $0) < 0 }, "inside, round \(round)")
                if p.synthetic {
                    #expect(zones.contains { abs(gap(p.coordinate, $0)) <= 1 }, "synthetic off the rim, round \(round)")
                }
                if zones.contains(where: { gap(p.coordinate, $0) <= Contract.keepMarginMetres }) {
                    #expect(p.keep, "near point not keep, round \(round)")
                }
                if i > 0, !p.breakBefore {
                    let a = out[i - 1].coordinate
                    #expect(!zones.contains { edgeGap(a, p.coordinate, $0) < -Contract.rimToleranceMetres },
                            "unbroken pair enters a zone, round \(round)")
                }
            }
            // Both ends of a raw edge that passes near a zone are kept, when they are emitted at all.
            for (a, b) in zip(input, input.dropFirst())
            where zones.contains(where: { edgeGap(a.coordinate, b.coordinate, $0) <= Contract.keepMarginMetres }) {
                for p in out where !p.synthetic && (p.timestamp == a.timestamp || p.timestamp == b.timestamp) {
                    if !zones.contains(where: { gap(p.coordinate, $0) <= Contract.keepMarginMetres }) { vertexOfNearEdge += 1 }
                    #expect(p.keep, "vertex of a near edge not keep, round \(round)")
                }
            }
            // Split invariance at a random cut.
            let cut = Int.random(in: 0...input.count, using: &rng)
            var state = ZoneFilterState()
            let split = f.filter(Array(input[..<cut]), zones: zones, state: &state)
                + f.filter(Array(input[cut...]), zones: zones, state: &state)
                + f.finish(zones: zones, state: &state)
            #expect(split == out, "split differs, round \(round)")
        }
        #expect(vertexOfNearEdge > 0, "no vertex was near a zone by its edge alone")
    }
}
