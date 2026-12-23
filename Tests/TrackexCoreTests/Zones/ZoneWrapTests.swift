import Foundation
import Testing
@testable import TrackexCore

private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
/// 0.0005 degrees west of the antimeridian: about 55 m at latitude 10.
private let centreLongitude = 179.9995

/// A coordinate `east`/`north` metres from (lat 10, lon 179.9995), longitude brought into -180...180.
private func at(east: Double, north: Double = 0) -> Coordinate {
    var lon = centreLongitude + east / (metresPerDegree * cos(10 * Double.pi / 180))
    if lon > 180 { lon -= 360 }
    return Coordinate(latitude: 10 + north / metresPerDegree, longitude: lon)
}

private func pt(_ seconds: Int, east: Double, north: Double = 0) -> Point {
    let c = at(east: east, north: north)
    return Point(timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(seconds)), utcOffsetMinutes: 0,
                 latitude: c.latitude, longitude: c.longitude, altitude: 0, horizontalAccuracy: 5,
                 speed: 5, course: 90, source: .phone)
}

private func run(_ points: [Point], _ zones: [ZoneCircle]) -> [Point] {
    var state = ZoneFilterState()
    let f = ZoneFilter()
    return f.filter(points, zones: zones, state: &state) + f.finish(zones: zones, state: &state)
}

/// A zone that reaches over the antimeridian holds the fixes on both sides of it (#90, #112, #131).
@Suite struct ZoneWrapTests {
    private let zone = ZoneCircle(centre: at(east: 0), radiusMetres: 150)

    @Test func containmentIsTheSameOnBothSidesOfTheAntimeridian() throws {
        let set = ZoneSet(circles: [zone])
        #expect(at(east: 100).longitude < 0)
        #expect(set.contains(at(east: 100)) && set.contains(at(east: -100)))
        #expect(set.contains(at(east: 149)) && set.contains(at(east: -149)))
        #expect(!set.contains(at(east: 151)) && !set.contains(at(east: -151)))
        let depth = try #require(set.distanceToEdge(at(east: 100)))
        #expect(abs(depth + 50) < 0.01)
    }

    @Test func aTrackAcrossTheAntimeridianLeavesNoInteriorFix() throws {
        let points = (0..<11).map { pt($0 * 10, east: -500 + Double($0) * 100) }
        let out = run(points, [zone])
        let set = ZoneSet(circles: [zone])
        #expect(!out.isEmpty)
        #expect(out.allSatisfy { !set.contains($0) })
        #expect(out.allSatisfy { (-180...180).contains($0.longitude) })
        let reentry = try #require(out.first { $0.synthetic && $0.breakBefore })
        #expect(reentry.longitude < 0)
        #expect(abs(ZoneGeometry.distance(from: zone.centre, to: reentry.coordinate) - 150) < 0.5)
    }

    @Test func anEdgeThatCrossesTheZoneIsCutAndOneThatPassesByIsNot() {
        let crossing = run([pt(0, east: -200), pt(10, east: 200)], [zone])
        #expect(crossing.count == 4)
        #expect(crossing.filter(\.breakBefore).count == 1)

        let passing = run([pt(0, east: -200, north: 300), pt(10, east: 200, north: 300)], [zone])
        #expect(passing.count == 2)
        #expect(!passing.contains { $0.breakBefore || $0.synthetic })
    }

    @Test func circleClipCutsALineAcrossTheAntimeridianOnlyWhereItCrosses() {
        let through = [at(east: -400), at(east: -200), at(east: 200), at(east: 400)]
        let pieces = CircleClip.outside(through, circles: [zone])
        #expect(pieces.count == 2)
        #expect(pieces.flatMap { $0 }.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(CircleClip.crosses(from: at(east: -200), to: at(east: 200), circle: zone))

        let past = through.map { Coordinate(latitude: $0.latitude + 300 / metresPerDegree, longitude: $0.longitude) }
        #expect(CircleClip.outside(past, circles: [zone]) == [past])
        #expect(!CircleClip.crosses(from: past[1], to: past[2], circle: zone))
    }

    @Test func aZoneFarFromTheAntimeridianIgnoresAnEdgeAcrossIt() {
        let far = ZoneCircle(centre: Coordinate(latitude: 10, longitude: 0), radiusMetres: 5000)
        #expect(!CircleClip.crosses(from: at(east: -200), to: at(east: 200), circle: far))
        #expect(run([pt(0, east: -200), pt(10, east: 200)], [far]).count == 2)
    }

    @Test func anEdgeAcrossTheAntimeridianMeetsAZoneAtItsFarEnd() {
        // 0.0012 degrees west of Greenwich is about 133 m from a 150 m zone there.
        let greenwich = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 150)
        let east = Coordinate(latitude: 0, longitude: 179.9995)
        let west = Coordinate(latitude: 0, longitude: -0.0012)
        #expect(ZoneSet(circles: [greenwich]).contains(west))
        let forward = CircleClip.outside([east, west], circles: [greenwich])
        let backward = CircleClip.outside([west, east], circles: [greenwich])
        #expect(!forward.joined().contains(west))
        #expect(!backward.joined().contains(west))
        #expect(CircleClip.crosses(from: east, to: west, circle: greenwich))
        #expect(CircleClip.crosses(from: west, to: east, circle: greenwich))
    }

    @Test func longitudeIsUnwrappedTheShortWay() {
        #expect(abs(ZoneGeometry.unwrapped(-179.9, near: 179.9) - 180.1) < 1e-9)
        #expect(ZoneGeometry.unwrapped(10, near: 20) == 10)
        #expect(ZoneGeometry.unwrapped(180, near: 0) == 180)
        #expect(ZoneGeometry.unwrapped(-180, near: 0) == -180)
        #expect(ZoneGeometry.point(at: 0.5, from: at(east: -100), to: at(east: 100)).longitude <= 180)
    }

    /// A cleared circle on one side of the antimeridian masks a line that passes close by on the other side.
    @Test func aLineAcrossTheAntimeridianFromACircleIsMasked() {
        let circle = ZoneCircle(centre: at(east: 0), radiusMetres: 50)
        func line(from: Double, to: Double) -> TrackLine {
            TrackLine(coordinates: [at(east: from), at(east: to)], source: .phone, meanSpeed: nil, visits: 1)
        }
        let near = line(from: 60, to: 11_000)
        #expect(near.coordinates.allSatisfy { $0.longitude < 0 })
        #expect(near.masked(by: [circle]).cutAt == [circle])
        #expect(line(from: -60, to: 60).masked(by: [circle]).cutAt == [circle], "the line runs over the circle")
        #expect(line(from: 1_000, to: 11_000).masked(by: [circle]).cutAt.isEmpty, "more than ten radii from the rim")
        #expect(line(from: -11_000, to: -1_000).masked(by: [circle]).cutAt.isEmpty)
    }
}
