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
}
