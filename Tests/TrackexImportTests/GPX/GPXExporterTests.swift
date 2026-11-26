import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

@Suite struct GPXExporterTests {
    private let day = LocalDay(year: 2026, month: 3, day: 14)!
    private let base = Date(timeIntervalSince1970: 1_773_492_000.25)

    private func point(
        _ i: Int, lat: Double = 10, lon: Double = 20, altitude: Double? = nil, speed: Double = -1,
        source: PointSource = .phone, breakBefore: Bool = false
    ) -> Point {
        Point(
            timestamp: base.addingTimeInterval(Double(i) * 5), utcOffsetMinutes: 0,
            latitude: lat + Double(i) * 0.0002, longitude: lon + Double(i) * 0.0001, altitude: altitude,
            horizontalAccuracy: 5, speed: speed, course: -1, source: source, breakBefore: breakBefore)
    }

    @Test func roundTripsPointsBreaksElevationAndSpeed() throws {
        let points = [
            point(0, altitude: 12.5, speed: 2.5, breakBefore: true), point(1, altitude: 13, speed: 3),
            point(2, speed: 0), point(3, altitude: 11.25, speed: 4.5, breakBefore: true), point(4, speed: 5)
        ]
        let data = try #require(GPXExporter.data(for: day, points: points, clipCircles: []))
        let tracks = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 })
        #expect(tracks.count == 1)
        let back = tracks[0]
        #expect(back.count == points.count)
        for (a, b) in zip(points, back) {
            #expect(a.latitude == b.latitude && a.longitude == b.longitude)
            // CoreGPX reads times to the whole second; the file itself carries the fraction (checked below).
            #expect(abs(a.timestamp.timeIntervalSince(b.timestamp)) < 1)
            #expect(a.altitude == b.altitude)
            #expect(a.speed == b.speed)
            #expect(a.breakBefore == b.breakBefore)
        }
        let text = String(bytes: data, encoding: .utf8) ?? ""
        #expect(text.contains("<time>2026-03-14T"))
        #expect(text.contains(".250Z</time>"))
        #expect(text.components(separatedBy: "<trkseg>").count == 3)
    }

    @Test func missingElevationAndSpeedAreNotWritten() throws {
        let data = try #require(GPXExporter.data(for: day, points: [point(0), point(1)], clipCircles: []))
        let text = String(bytes: data, encoding: .utf8) ?? ""
        #expect(!text.contains("<ele>") && !text.contains("speed"))
    }

    @Test func emptyDayGivesNoExport() {
        #expect(GPXExporter.data(for: day, points: [], clipCircles: []) == nil)
        let inside = ZoneCircle(centre: Coordinate(latitude: 10, longitude: 20), radiusMetres: 5000)
        #expect(GPXExporter.data(for: day, points: [point(0), point(1)], clipCircles: [inside]) == nil)
    }

    @Test func pointsInsideAZoneAreNeverWritten() throws {
        let points = (0..<7).map { point($0) }
        // 0.0001 degrees of longitude is about 11 m here; a zone around point 3 covers points 2 to 4.
        let zone = ZoneCircle(
            centre: Coordinate(latitude: points[3].latitude, longitude: points[3].longitude), radiusMetres: 30)
        let data = try #require(GPXExporter.data(for: day, points: points, clipCircles: [zone]))
        let tracks = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 })
        let back = tracks.flatMap { $0 }
        let set = ZoneSet(circles: [zone])
        #expect(!back.isEmpty && back.count < points.count)
        #expect(back.allSatisfy { !set.contains($0) })
        // The run is cut where the zone was: the first point after it starts a new segment.
        #expect(back.filter(\.breakBefore).count == 2)
    }

    @Test func pointsHiddenByAHigherPrioritySourceAreLeftOut() throws {
        let phone = point(0, source: .phone)
        let far = Point(
            timestamp: base.addingTimeInterval(3600), utcOffsetMinutes: 0, latitude: 11, longitude: 21,
            altitude: nil, horizontalAccuracy: -1, speed: -1, course: -1, source: .gpx)
        let overlapped = Point(
            timestamp: phone.timestamp, utcOffsetMinutes: 0, latitude: 12, longitude: 22,
            altitude: nil, horizontalAccuracy: -1, speed: -1, course: -1, source: .gpx)
        let data = try #require(GPXExporter.data(for: day, points: [phone, overlapped, far], clipCircles: []))
        let back = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 }).flatMap { $0 }
        #expect(back.count == 2 && back.allSatisfy { $0.latitude != 12 })
    }

    @Test func escapesXMLInTheName() {
        #expect(GPXExporter.escape("a&b<c>\"d'") == "a&amp;b&lt;c&gt;&quot;d&apos;")
    }

    @Test func fileNameIsTheLocalDay() {
        #expect(GPXExporter.fileName(for: day) == "trackex-2026-03-14.gpx")
    }

    // MARK: Fix round: the day map's own splits, clipping and privacy

    private func plain(
        at seconds: Double, lat: Double = 10, lon: Double = 20, source: PointSource = .phone,
        event: PointEvent? = nil
    ) -> Point {
        Point(
            timestamp: base.addingTimeInterval(seconds), utcOffsetMinutes: 0, latitude: lat, longitude: lon,
            altitude: nil, horizontalAccuracy: 5, speed: -1, course: -1, source: source, event: event)
    }

    private func segmentCount(_ data: Data?) throws -> Int {
        let text = String(bytes: try #require(data), encoding: .utf8) ?? ""
        return text.components(separatedBy: "<trkseg>").count - 1
    }

    @Test func splitsAtGapsArrivalsAndSourceSwitchesLikeTheMap() throws {
        // A gap over ten minutes.
        let gap = [plain(at: 0), plain(at: 5), plain(at: 5 + Contract.segmentGapSeconds + 1), plain(at: 700)]
        #expect(try segmentCount(GPXExporter.data(for: day, points: gap, clipCircles: [])) == 2)
        // A gap of exactly ten minutes stays one segment, as on the map.
        let edge = [plain(at: 0), plain(at: Contract.segmentGapSeconds)]
        #expect(try segmentCount(GPXExporter.data(for: day, points: edge, clipCircles: [])) == 1)
        // An arrival ends the segment.
        let arrived = [plain(at: 0), plain(at: 5, event: .arrived), plain(at: 10), plain(at: 15)]
        #expect(try segmentCount(GPXExporter.data(for: day, points: arrived, clipCircles: [])) == 2)
        // A source switch (far enough apart that neither source hides the other).
        let switched = [plain(at: 0), plain(at: 5), plain(at: 400, source: .gpx), plain(at: 405, source: .gpx)]
        #expect(try segmentCount(GPXExporter.data(for: day, points: switched, clipCircles: [])) == 2)
    }

    @Test func segmentsMatchTheMapRuleExactly() throws {
        let points = [
            plain(at: 0), plain(at: 5, event: .arrived), plain(at: 10), plain(at: 900), plain(at: 905),
            plain(at: 1300, source: .gpx), plain(at: 1305, source: .gpx)
        ]
        let shown = DisplayedPoints.displayed(points)
        let expected = RouteSegments.split(shown).count
        #expect(try segmentCount(GPXExporter.data(for: day, points: points, clipCircles: [])) == expected)
        #expect(expected == 4)
    }

    @Test func anEdgeThroughAZoneBetweenTwoKeptPointsEndsTheSegment() throws {
        // Both points are outside the zone (about 111 m either side), but the edge between them crosses it.
        let before = plain(at: 0, lat: 10, lon: 19.999)
        let after = plain(at: 5, lat: 10, lon: 20.001)
        let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: 20), radiusMetres: 30)
        #expect(!ZoneSet(circles: [zone]).contains(before) && !ZoneSet(circles: [zone]).contains(after))
        let data = GPXExporter.data(for: day, points: [before, after], clipCircles: [zone])
        #expect(try segmentCount(data) == 2)
        // A zone the edge misses leaves one segment.
        let aside = ZoneCircle(centre: Coordinate(latitude: 10.01, longitude: 20), radiusMetres: 30)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [before, after], clipCircles: [aside])) == 1)
    }

    @Test func aRoundedPointJustOutsideAZoneRimNeverLandsInside() throws {
        // Longitudes this small are written with nine decimals. Put the rim a fifth of a billionth of a
        // degree above a nine-decimal value, and the point two fifths above it: outside by a hair, but
        // writing it rounds it down to the value inside the zone.
        let grid = 0.00009
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        let zone = ZoneCircle(
            centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: (grid + 2e-10) * metresPerDegree)
        let rim = plain(at: 0, lat: 0, lon: grid + 4e-10)
        let far = plain(at: 5, lat: 0, lon: 0.01)
        let set = ZoneSet(circles: [zone])
        #expect(!set.contains(rim))
        let data = try #require(GPXExporter.data(for: day, points: [rim, far], clipCircles: [zone]))
        let written = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 }).flatMap { $0 }
        #expect(!written.isEmpty)
        #expect(written.allSatisfy { !set.contains($0) })
    }

    /// #75: a purged area keeps its rounding guard for points recorded before the purge, with no zone left, and
    /// clips nothing recorded after it.
    @Test func aPurgedAreaGuardsOldPointsByItsRimAndLeavesLaterOnesAlone() throws {
        let grid = 0.00009
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        let circle = ZoneCircle(
            centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: (grid + 2e-10) * metresPerDegree)
        let rim = plain(at: 0, lat: 0, lon: grid + 4e-10)
        let far = plain(at: 5, lat: 0, lon: 0.01)
        let set = ZoneSet(circles: [circle])
        let purged = PurgedArea(circle: circle, deletedAt: far.timestamp.addingTimeInterval(1), confirmedAt: nil)
        let data = try #require(GPXExporter.data(for: day, points: [rim, far], clipCircles: [], purgedAreas: [purged]))
        let written = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 }).flatMap { $0 }
        #expect(!written.isEmpty)
        #expect(written.allSatisfy { !set.contains($0) })

        let later = PurgedArea(circle: circle, deletedAt: rim.timestamp.addingTimeInterval(-1), confirmedAt: nil)
        let kept = try #require(GPXExporter.data(for: day, points: [rim, far], clipCircles: [], purgedAreas: [later]))
        #expect(try GPXImporter.parse(kept, utcOffsetMinutes: { _ in 0 }).flatMap { $0 }.count == 2)
    }

    @Test func longitude180IsWrittenInsideTheGPX11Range() throws {
        let data = try #require(GPXExporter.data(for: day, points: [plain(at: 0, lat: 10, lon: 180)], clipCircles: []))
        let text = String(bytes: data, encoding: .utf8) ?? ""
        #expect(!text.contains("lon=\"180"))
        #expect(text.contains("lon=\"-180"))
    }

    @Test func millisecondsComeFromIntegerMilliseconds() throws {
        let seconds = 1_773_492_000.0
        for ms in 0..<1000 {
            let date = Date(timeIntervalSince1970: seconds + Double(ms) / 1000)
            let data = try #require(GPXExporter.data(for: day, points: [plain(at: date.timeIntervalSince(base))], clipCircles: []))
            let text = String(bytes: data, encoding: .utf8) ?? ""
            let fraction = String(format: ".%03dZ</time>", ms)
            #expect(text.contains(fraction), "millisecond \(ms)")
        }
    }

    @Test func aFailedWriteLeavesNoTemporaryDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpx-write-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A name over the 255-byte limit makes the write fail after the directory exists.
        #expect(throws: (any Error).self) {
            try GPXExporter.writeFile(Data("x".utf8), named: String(repeating: "a", count: 300), in: root)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let url = try GPXExporter.writeFile(Data("x".utf8), named: "ok.gpx", in: root)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Fix round 2: privacy both ways, stored coordinates, antimeridian

    @Test func aStoredPointInsideAZoneIsDroppedEvenWhenItsWrittenValueRoundsOutside() throws {
        // Rim a fifth of a billionth of a degree under a nine-decimal value; the stored point is two
        // fifths under it, so it is inside, but writing rounds it up onto the value outside the zone.
        let grid = 0.00009
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        let zone = ZoneCircle(
            centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: (grid - 2e-10) * metresPerDegree)
        let set = ZoneSet(circles: [zone])
        let stored = plain(at: 0, lat: 0, lon: grid - 4e-10)
        #expect(set.contains(stored))
        let far = plain(at: 5, lat: 0, lon: 0.01)
        let data = try #require(GPXExporter.data(for: day, points: [stored, far], clipCircles: [zone]))
        let written = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 }).flatMap { $0 }
        #expect(written.count == 1)
        #expect(written.allSatisfy { $0.longitude > 0.001 })
    }

    @Test func storedLongitude180ClipsAgainstAZoneJustBeforeTheAntimeridian() throws {
        // Both points are outside the zone, and the stored edge 179.999 to 180 passes through it. Written
        // as -180 the edge would run across the world and miss it, so the clip must use the stored value.
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 179.9996), radiusMetres: 10)
        let a = plain(at: 0, lat: 0, lon: 179.999)
        let b = plain(at: 5, lat: 0, lon: 180)
        #expect(!ZoneSet(circles: [zone]).contains(a) && !ZoneSet(circles: [zone]).contains(b))
        #expect(try segmentCount(GPXExporter.data(for: day, points: [a, b], clipCircles: [zone])) == 2)
    }

    @Test func aReaderThatWrapsLongitudeCannotDrawAnEdgeThroughAZone() throws {
        // Stored 179.999 then -179.999: a wrapping reader draws the short way, through the zone at 180.
        let onEast = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 180), radiusMetres: 30)
        let a = plain(at: 0, lat: 0, lon: 179.999)
        let b = plain(at: 5, lat: 0, lon: -179.999)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [a, b], clipCircles: [onEast])) == 2)
        // The same edge with the zone named by its western longitude.
        let onWest = ZoneCircle(centre: Coordinate(latitude: 0, longitude: -180), radiusMetres: 30)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [a, b], clipCircles: [onWest])) == 2)
        // Stored 180 then -179.999, with the zone just across the line at -179.9996.
        let across = ZoneCircle(centre: Coordinate(latitude: 0, longitude: -179.9996), radiusMetres: 10)
        let c = plain(at: 0, lat: 0, lon: 180)
        let d = plain(at: 5, lat: 0, lon: -179.999)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [c, d], clipCircles: [across])) == 2)
        // A zone far from the edge changes nothing.
        let far = ZoneCircle(centre: Coordinate(latitude: 40, longitude: 0), radiusMetres: 30)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [a, b], clipCircles: [far])) == 1)
    }

    @Test func pointsHalfAWorldApartNeverShareASegment() throws {
        // Both ways round are 180 degrees; the zone sits on the way the exporter used not to check.
        let a = plain(at: 0, lat: 0, lon: -1)
        let b = plain(at: 5, lat: 0, lon: 179)
        let west = ZoneCircle(centre: Coordinate(latitude: 0, longitude: -91), radiusMetres: 30)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [a, b], clipCircles: [west])) == 2)
    }

    @Test func writingLongitude180EndsTheSegmentInsteadOfJoiningAcrossTheWorld() throws {
        let a = plain(at: 0, lat: 0, lon: 179.9999)
        let b = plain(at: 5, lat: 0, lon: 180)
        #expect(try segmentCount(GPXExporter.data(for: day, points: [a, b], clipCircles: [])) == 2)
    }
}
