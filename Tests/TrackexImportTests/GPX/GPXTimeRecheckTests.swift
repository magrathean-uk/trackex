import Foundation
import Testing
@testable import TrackexImport

/// The second re-check of the GPX time reader: speed and course from the real point only, a vendor `time`
/// never read as the point's time, and the date-range check made on the instant, not the rounded millisecond.
/// Coordinates are invented.
@Suite struct GPXTimeRecheckTests {
    /// 2026-05-01T08:00:00Z.
    private static let base = 1_777_622_400.0

    private static func gpx(version: String, body: String) -> Data {
        let ns = version == "1.1" ? "http://www.topografix.com/GPX/1/1" : "http://www.topografix.com/GPX/1/0"
        return Data(
            ("<?xml version=\"1.0\"?><gpx version=\"\(version)\" creator=\"t\" xmlns=\"\(ns)\">"
                + "<trk><trkseg>\(body)</trkseg></trk></gpx>").utf8)
    }

    private static func pt(_ n: Int, _ inner: String) -> String {
        "<trkpt lat=\"0.\(n)\" lon=\"0.1\">\(inner)</trkpt>"
    }

    private static func time(_ text: String) -> String { "<time>\(text)</time>" }

    private static let vendorTime = "<time xmlns=\"urn:vendor\">2026-05-01T09:00:00Z</time>"

    // MARK: 1. GPX 1.0 speed and course

    @Test func aNestedVendorPointDoesNotOverrideSpeedAndCourse() throws {
        let nested = "<trkpt xmlns=\"urn:vendor\"><speed>9</speed><course>90</course></trkpt>"
        let body = Self.pt(1, Self.time("2026-05-01T08:00:00Z") + "<course>30</course><speed>3</speed>" + nested)
        let point = try #require(GPXImporter.parse(Self.gpx(version: "1.0", body: body)).first?.first)
        #expect(point.speed == 3 && point.course == 30)
    }

    @Test func aNestedVendorWrapperDoesNotOverrideSpeedAndCourse() throws {
        let wrapper = "<vendor><speed>9</speed><course>90</course></vendor>"
        let body = Self.pt(1, Self.time("2026-05-01T08:00:00Z") + "<speed>3</speed><course>30</course>" + wrapper)
        let point = try #require(GPXImporter.parse(Self.gpx(version: "1.0", body: body)).first?.first)
        #expect(point.speed == 3 && point.course == 30)
    }

    @Test func aVendorNamespaceSpeedAndCourseAreNotRead() throws {
        let vendor = "<speed xmlns=\"urn:vendor\">9</speed><course xmlns=\"urn:vendor\">90</course>"
        let body = Self.pt(1, Self.time("2026-05-01T08:00:00Z") + "<speed>3</speed><course>30</course>" + vendor)
        let point = try #require(GPXImporter.parse(Self.gpx(version: "1.0", body: body)).first?.first)
        #expect(point.speed == 3 && point.course == 30)

        let onlyVendor = Self.pt(1, Self.time("2026-05-01T08:00:00Z") + vendor)
        let bare = try #require(GPXImporter.parse(Self.gpx(version: "1.0", body: onlyVendor)).first?.first)
        #expect(bare.speed == -1 && bare.course == -1)
    }

    // MARK: 2. A vendor time is not the point's time

    @Test(arguments: ["1.1", "1.0"])
    func aPointWhoseOnlyTimeIsAVendorTimeIsUntimed(version: String) {
        let body = Self.pt(1, Self.vendorTime) + Self.pt(2, Self.time("2026-05-01T08:00:01Z"))
        #expect(throws: GPXImportError.missingTime(count: 1)) {
            try GPXImporter.parse(Self.gpx(version: version, body: body))
        }
    }

    @Test func theRecheckInputIsUntimed() {
        let body = Self.pt(1, "<time xmlns=\"urn:vendor\">2026-05-01T08:00:00Z</time>")
        #expect(throws: GPXImportError.missingTime(count: 1)) {
            try GPXImporter.parse(Self.gpx(version: "1.1", body: body))
        }
    }

    @Test(arguments: ["1.1", "1.0"])
    func theGPXTimeWinsOverALaterVendorTime(version: String) throws {
        let body = Self.pt(1, Self.time("2026-05-01T10:00:00+02:00") + Self.vendorTime)
            + Self.pt(2, Self.time("2026-05-01T08:00:01Z"))
        let points = try #require(GPXImporter.parse(Self.gpx(version: version, body: body)).first)
        #expect(points.map { $0.timestamp.timeIntervalSince1970 - Self.base } == [0, 1])
    }

    @Test(arguments: ["1.1", "1.0"])
    func theGPXTimeWinsOverAnEarlierVendorTime(version: String) throws {
        let body = Self.pt(1, Self.vendorTime + Self.time("2026-05-01T08:00:00Z"))
        let points = try #require(GPXImporter.parse(Self.gpx(version: version, body: body)).first)
        #expect(points.map { $0.timestamp.timeIntervalSince1970 - Self.base } == [0])
    }

    // MARK: 3. The range check is on the instant

    private static let earliest = 631_152_000.0
    private static let latest = 4_133_980_800.0

    private static func outcome(_ version: String, _ text: String) throws -> (kept: [Double], skipped: Int) {
        let body = Self.pt(1, Self.time("2026-05-01T08:00:00Z")) + Self.pt(2, Self.time(text))
        let parsed = try GPXImporter.parseCounting(Self.gpx(version: version, body: body), utcOffsetMinutes: { _ in 0 })
        return (parsed.tracks.flatMap { $0 }.map { $0.timestamp.timeIntervalSince1970 }, parsed.skipped)
    }

    @Test(arguments: ["1.1", "1.0"])
    func aTimeJustInsideTheRangeIsKept(version: String) throws {
        let top = try Self.outcome(version, "2100-12-31T23:59:59.9995Z")
        #expect(top.skipped == 0 && top.kept == [Self.base, Self.latest])
        let bottom = try Self.outcome(version, "1990-01-01T00:00:00Z")
        #expect(bottom.skipped == 0 && bottom.kept == [Self.base, Self.earliest])
        let offset = try Self.outcome(version, "1990-01-01T02:00:00+02:00")
        #expect(offset.skipped == 0 && offset.kept == [Self.base, Self.earliest])
    }

    @Test(arguments: ["1.1", "1.0"])
    func aTimeJustOutsideTheRangeIsSkipped(version: String) throws {
        for text in ["1989-12-31T23:59:59.9995Z", "1989-12-31T23:59:59Z", "2101-01-01T00:00:00Z", "2101-01-01T00:00:00.0004Z"] {
            let result = try Self.outcome(version, text)
            #expect(result.skipped == 1 && result.kept == [Self.base], "\(text)")
        }
    }
}
