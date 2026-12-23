import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

/// #59: GPX elements under a namespace prefix read like the default-namespaced file.
/// #76: a Trackex day export keeps each point's capture offset, so a re-import keeps its local day.
@Suite struct GPXNamespaceOffsetTests {
    /// The fixture with its GPX namespace bound to `g:` and every GPX element prefixed; vendor elements
    /// (`gpxtpx:`) keep their own prefix.
    private func prefixed(_ name: String, namespace: String) throws -> Data {
        var text = String(bytes: try gpxFixture(name), encoding: .utf8) ?? ""
        text = text.replacingOccurrences(of: "xmlns=\"\(namespace)\"", with: "xmlns:g=\"\(namespace)\"")
        let gpxElements = try Regex(#"<(/?)(gpx|trk|name|trkseg|trkpt|ele|time|extensions|speed|course)([ >])"#)
        text = text.replacing(gpxElements) { match in
            "<\(match.output[1].substring ?? "")g:\(match.output[2].substring ?? "")\(match.output[3].substring ?? "")"
        }
        #expect(text.contains("<g:trkpt ") && !text.contains("<trkpt "))
        return Data(text.utf8)
    }

    @Test func aPrefixedGPX11FileGivesTheSamePointsAsTheDefaultNamespacedOne() throws {
        let offset: (Date) -> Int = { _ in 60 }
        let plain = try GPXImporter.parse(gpxFixture("two-segments-1.1.gpx"), utcOffsetMinutes: offset)
        let qualified = try GPXImporter.parse(
            prefixed("two-segments-1.1.gpx", namespace: "http://www.topografix.com/GPX/1/1"), utcOffsetMinutes: offset)
        #expect(qualified == plain)
        let p = try #require(qualified.first)
        #expect(p.count == 10)
        #expect(p.enumerated().filter { $0.element.breakBefore }.map(\.offset) == [0, 5])
        #expect(p[0].timestamp == Date(timeIntervalSince1970: 1_772_366_400))
        #expect(p[0..<5].allSatisfy { $0.speed == 2.5 })
    }

    @Test func aPrefixedGPX10FileKeepsLegacySpeedAndCourse() throws {
        let plain = try GPXImporter.parse(gpxFixture("legacy-1.0.gpx"), utcOffsetMinutes: { _ in 0 })
        let qualified = try GPXImporter.parse(
            prefixed("legacy-1.0.gpx", namespace: "http://www.topografix.com/GPX/1/0"), utcOffsetMinutes: { _ in 0 })
        #expect(qualified == plain)
        let p = try #require(qualified.first)
        #expect(p.count == 4 && p.allSatisfy { $0.speed == 4.0 && $0.course == 0 })
    }

    @Test func prefixedTracksUnderADefaultNamespacedRootAreRead() throws {
        let original = try gpxFixture("two-segments-1.1.gpx")
        var xml = try #require(String(data: original, encoding: .utf8))
        xml = xml.replacingOccurrences(of: "<gpx ", with: "<gpx xmlns:g=\"http://www.topografix.com/GPX/1/1\" ")
        for tag in ["trk", "trkseg", "trkpt"] {
            xml = xml.replacingOccurrences(of: "<\(tag)>", with: "<g:\(tag)>")
                .replacingOccurrences(of: "<\(tag) ", with: "<g:\(tag) ")
                .replacingOccurrences(of: "</\(tag)>", with: "</g:\(tag)>")
        }
        #expect(try GPXImporter.parse(Data(xml.utf8), utcOffsetMinutes: { _ in 0 })
            == GPXImporter.parse(original, utcOffsetMinutes: { _ in 0 }))
    }

    /// Only a prefix bound to a GPX namespace, wherever it is declared, costs the file a second pass.
    @Test func onlyAFileWithAGPXPrefixIsRewritten() throws {
        let gpx11 = "http://www.topografix.com/GPX/1/1"
        let text = try #require(String(bytes: gpxFixture("two-segments-1.1.gpx"), encoding: .utf8))
        func declaring(_ declaration: String, on element: String = "gpx") -> Data {
            Data(text.replacingOccurrences(of: "<\(element)>", with: "<\(element) >")
                .replacingOccurrences(of: "<\(element) ", with: "<\(element) \(declaration) ").utf8)
        }
        let schema = "xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:schemaLocation=\"\(gpx11) \(gpx11)/gpx.xsd\""
        #expect(!GPXNamespace.mayPrefixGPX(declaring(schema)))
        let export = try #require(GPXExporter.data(for: nearMidnight()[0].day, points: nearMidnight(), clipCircles: []))
        #expect(String(bytes: export, encoding: .utf8)?.contains("xmlns:trackex=") == true)
        #expect(!GPXNamespace.mayPrefixGPX(export))

        #expect(GPXNamespace.mayPrefixGPX(declaring("xmlns:g=\"\(gpx11)\"")))
        #expect(GPXNamespace.mayPrefixGPX(declaring("xmlns:g = '\(gpx11)'", on: "trk")))
        let written = gpx11.replacingOccurrences(of: "http", with: "&#104;ttp")
        #expect(GPXNamespace.mayPrefixGPX(declaring("xmlns:g=\"\(written)\"")))
        #expect(GPXNamespace.mayPrefixGPX(Data([0xFE, 0xFF, 0x00, 0x3C])))
    }

    /// The rewrite may repeat a namespace name on every element, so a small file could grow without bound.
    @Test func aRewriteThatGrowsPastItsLimitIsRefused() throws {
        let file = try prefixed("two-segments-1.1.gpx", namespace: "http://www.topografix.com/GPX/1/1")
        #expect(try GPXNamespace.unprefixed(file) != nil)
        #expect(throws: GPXImportError.namespacesTooLarge) { try GPXNamespace.unprefixed(file, limit: 300) }

        let long = "urn:" + String(repeating: "a", count: GPXNamespace.maximumURIBytes)
        let text = try #require(String(bytes: gpxFixture("two-segments-1.1.gpx"), encoding: .utf8))
            .replacingOccurrences(of: "<gpx ", with: "<gpx xmlns:long=\"\(long)\" ")
        #expect(throws: GPXImportError.namespacesTooLarge) { try GPXImporter.parse(Data(text.utf8)) }
    }

    /// Fixes either side of local midnight at UTC+1, imported on a phone at UTC-5.
    private func nearMidnight() -> [Point] {
        // 2026-03-14 22:50 UTC is 23:50 at UTC+1; the last fixes fall after local midnight.
        let start = Date(timeIntervalSince1970: 1_773_528_600)
        return (0..<6).map { i in
            Point(
                timestamp: start.addingTimeInterval(Double(i) * 240), utcOffsetMinutes: 60,
                latitude: 10 + Double(i) * 0.0002, longitude: 20, altitude: nil, horizontalAccuracy: 5,
                speed: 1, course: -1, source: .phone, breakBefore: i == 0)
        }
    }

    @Test func aTrackexExportKeepsEachPointsLocalDayOnReimport() throws {
        let points = nearMidnight()
        #expect(Set(points.map(\.day)).count == 2)
        let data = try #require(GPXExporter.data(for: points[0].day, points: points, clipCircles: []))
        let back = try #require(GPXImporter.parse(data, utcOffsetMinutes: { _ in -300 }).first)
        #expect(back.map(\.timestamp) == points.map(\.timestamp))
        #expect(back.map(\.utcOffsetMinutes) == points.map(\.utcOffsetMinutes))
        #expect(back.map(\.day) == points.map(\.day))
    }

    @Test func aGPXWithoutTheOffsetExtensionUsesTheImportersOffset() throws {
        let points = nearMidnight()
        let data = try #require(GPXExporter.data(for: points[0].day, points: points, clipCircles: []))
        let stripped = (String(bytes: data, encoding: .utf8) ?? "")
            .replacingOccurrences(of: "<trackex:offset>60</trackex:offset>", with: "")
        #expect(!stripped.contains("offset"))
        let back = try #require(GPXImporter.parse(Data(stripped.utf8), utcOffsetMinutes: { _ in -300 }).first)
        #expect(back.allSatisfy { $0.utcOffsetMinutes == -300 })
    }

    /// The export with every point's offset text replaced by `text`, imported on a phone at UTC-5.
    private func reimported(offsetText text: String) throws -> [Point] {
        let points = nearMidnight()
        let data = try #require(GPXExporter.data(for: points[0].day, points: points, clipCircles: []))
        let edited = (String(bytes: data, encoding: .utf8) ?? "")
            .replacingOccurrences(of: "<trackex:offset>60</trackex:offset>", with: "<trackex:offset>\(text)</trackex:offset>")
        return try #require(GPXImporter.parse(Data(edited.utf8), utcOffsetMinutes: { _ in -300 }).first)
    }

    /// An offset outside -12:00 to +14:00, too large for `Int` or not whole minutes is ignored, never a crash.
    @Test(arguments: ["-9223372036854775808", "9223372036854775807", "99999999999999999999", "900", "-721", "841", "1.5", "x"])
    func anOffsetOutsideTheRangeFallsBackToTheImportersOffset(text: String) throws {
        #expect(try reimported(offsetText: text).allSatisfy { $0.utcOffsetMinutes == -300 })
    }

    @Test(arguments: [-720, 840, 0])
    func anOffsetAtTheRangeEdgesIsKept(minutes: Int) throws {
        #expect(try reimported(offsetText: String(minutes)).allSatisfy { $0.utcOffsetMinutes == minutes })
    }
}
