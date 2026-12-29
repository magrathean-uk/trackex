import Foundation
import Testing
import TrackexCore

/// `fixtures/geometry/valid/zone-filter--cases.json` (docs/api/zone-fixtures.md), which the hub's tests read too.
private struct Fixture: Decodable {
    struct Centre: Decodable { var lat: Double; var lon: Double }
    struct Readings: Decodable {
        var utcOffsetMin: Int
        var altitude: Double
        var horizontalAccuracy: Double
        var speed: Double
        var course: Double
    }
    struct Raw: Decodable { var ms: Int64; var eastM: Double; var breakBefore: Bool? }
    struct Stored: Decodable {
        var ms: Int64
        var eastM: Double
        var synthetic: Bool
        var breakBefore: Bool
        var keep: Bool
    }
    struct Case: Decodable { var name: String; var radiiM: [Double]; var raw: [Raw]; var stored: [Stored] }

    var startMs: Int64
    var centre: Centre
    var point: Readings
    var cases: [Case]

    static func load() throws -> Fixture {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(
            Fixture.self, from: Data(contentsOf: root.appendingPathComponent("fixtures/geometry/valid/zone-filter--cases.json")))
    }

    private var metresPerDegreeEast: Double {
        Contract.earthRadiusMetres * cos(centre.lat * .pi / 180) * .pi / 180
    }

    func eastMetres(_ p: Point) -> Double { (p.longitude - centre.lon) * metresPerDegreeEast }

    func rawPoint(_ r: Raw) -> Point {
        Point(timestamp: Date(epochMilliseconds: startMs + r.ms), utcOffsetMinutes: point.utcOffsetMin,
              latitude: centre.lat, longitude: centre.lon + r.eastM / metresPerDegreeEast, altitude: point.altitude,
              horizontalAccuracy: point.horizontalAccuracy, speed: point.speed, course: point.course,
              source: .phone, breakBefore: r.breakBefore ?? false)
    }
}

@Suite struct SharedZoneFilterTests {
    @Test func theFilterStoresWhatTheSharedFixturesExpect() throws {
        let fixture = try Fixture.load()
        #expect(fixture.cases.map(\.name) == ["duplicate circles", "broken incoming edge", "shared timestamps"])
        let centre = Coordinate(latitude: fixture.centre.lat, longitude: fixture.centre.lon)
        for c in fixture.cases {
            let zones = c.radiiM.map { ZoneCircle(centre: centre, radiusMetres: $0) }
            let filter = ZoneFilter()
            var state = ZoneFilterState()
            let out = filter.filter(c.raw.map(fixture.rawPoint), zones: zones, state: &state)
                + filter.finish(zones: zones, state: &state)

            #expect(out.map { $0.timestamp.epochMilliseconds - fixture.startMs } == c.stored.map(\.ms), "\(c.name)")
            #expect(out.map(\.synthetic) == c.stored.map(\.synthetic), "\(c.name)")
            #expect(out.map(\.breakBefore) == c.stored.map(\.breakBefore), "\(c.name)")
            #expect(out.map(\.keep) == c.stored.map(\.keep), "\(c.name)")
            for (p, want) in zip(out, c.stored) {
                #expect(abs(fixture.eastMetres(p) - want.eastM) < 0.01, "\(c.name) at \(want.ms) ms")
                #expect(p.latitude == fixture.centre.lat, "\(c.name) at \(want.ms) ms")
                #expect(p.utcOffsetMinutes == fixture.point.utcOffsetMin && p.altitude == fixture.point.altitude
                    && p.horizontalAccuracy == fixture.point.horizontalAccuracy && p.speed == fixture.point.speed
                    && p.course == fixture.point.course && p.source == .phone && p.event == nil,
                    "\(c.name) at \(want.ms) ms")
            }
        }
    }
}
