import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

/// Synthetic GPX text for the reader tests. Coordinates are invented.
private enum Sample {
    /// 2026-05-01T08:00:00Z.
    static let base = 1_777_622_400.0
    static let gpx11 = "http://www.topografix.com/GPX/1/1"
    static let time = "<time>2026-05-01T08:00:00Z</time>"

    static func point(_ inner: String) -> String { "<trkpt lat=\"0.1\" lon=\"0.1\">\(inner)</trkpt>" }

    static func gpx(
        _ points: String, version: String? = "1.1", namespace: String = gpx11, prolog: String = "", metadata: String = ""
    ) -> String {
        let versionText = version.map { " version=\"\($0)\"" } ?? ""
        return "\(prolog)<gpx\(versionText) creator=\"t\" xmlns=\"\(namespace)\">\(metadata)"
            + "<trk><trkseg>\(points)</trkseg></trk></gpx>"
    }

    static func read(_ data: Data) throws -> GPXImporter.Parsed {
        try GPXImporter.parseCounting(data, utcOffsetMinutes: { _ in 0 })
    }

    /// The only point of a file that should have just one.
    static func only(_ text: String) throws -> Point {
        let points = try read(Data(text.utf8)).tracks.flatMap { $0 }
        #expect(points.count == 1)
        return try #require(points.first)
    }
}

/// What the streaming reader takes from a point, whatever wraps it or names it.
@Suite struct GPXReaderRuleTests {
    @Test func aVendorElevationOrExtensionsDoesNotReplaceTheGPXOne() throws {
        let inner = Sample.time + "<ele>5</ele><ele xmlns=\"urn:v\">99</ele>"
            + "<extensions><speed>3</speed><course>30</course></extensions>"
            + "<extensions xmlns=\"urn:v\"><speed>9</speed><course>90</course></extensions>"
        let point = try Sample.only(Sample.gpx(Sample.point(inner)))
        #expect(point.altitude == 5 && point.speed == 3 && point.course == 30)
    }

    @Test func anUnusualDefaultNamespaceReadsOffsetTimeFractionAndDirectSpeed() throws {
        let inner = "<time>2026-05-01T10:00:00.25+02:00</time><ele>7</ele><speed>3</speed><course>30</course>"
        let point = try Sample.only(
            Sample.gpx(Sample.point(inner), version: "1.2", namespace: "http://www.topografix.com/GPX/1/2"))
        #expect(point.timestamp.timeIntervalSince1970 == Sample.base + 0.25)
        #expect(point.altitude == 7 && point.speed == 3 && point.course == 30)
    }

    @Test func prefixedTracksUnderARootWithoutANamespaceAreRead() throws {
        let text = "<gpx version=\"1.1\" xmlns:g=\"\(Sample.gpx11)\"><g:trk><g:trkseg><g:trkpt lat=\"0.1\" lon=\"0.1\">"
            + "<g:time>2026-05-01T08:00:00Z</g:time><g:ele>4</g:ele></g:trkpt></g:trkseg></g:trk></gpx>"
        let point = try Sample.only(text)
        #expect(point.timestamp.timeIntervalSince1970 == Sample.base && point.altitude == 4)
    }

    @Test(arguments: [nil, "1.2", "1.0"])
    func aVersionOtherThan11TakesDirectSpeedAndCourse(version: String?) throws {
        let inner = Sample.time + "<speed>3</speed><course>30</course><extensions><speed>9</speed></extensions>"
        let point = try Sample.only(Sample.gpx(Sample.point(inner), version: version))
        #expect(point.speed == 3 && point.course == 30)
    }

    @Test(arguments: [nil, "1.2"])
    func anUnknownVersionFallsBackToSpeedAndCourseInExtensions(version: String?) throws {
        let inner = Sample.time + "<speed>x</speed><extensions><v:speed xmlns:v=\"urn:v\">3</v:speed><course>30</course></extensions>"
        let point = try Sample.only(Sample.gpx(Sample.point(inner), version: version))
        #expect(point.speed == 3 && point.course == 30)
    }

    @Test func aUTF16Version10FileKeepsSpeedAndCourse() throws {
        let inner = Sample.time + "<speed>3</speed><course>30</course>"
        let text = Sample.gpx(
            Sample.point(inner), version: "1.0", namespace: "http://www.topografix.com/GPX/1/0",
            prolog: "<?xml version=\"1.0\" encoding=\"UTF-16\"?>")
        let data = try #require(text.data(using: .utf16))
        let point = try #require(Sample.read(data).tracks.first?.first)
        #expect(point.speed == 3 && point.course == 30)
    }

    @Test func theEarliestStartTagWinsInsideExtensions() throws {
        let inner = Sample.time + "<extensions><v:speed xmlns:v=\"urn:v\">3<speed>9</speed></v:speed>"
            + "<course>x<course>30</course></course></extensions>"
        let point = try Sample.only(Sample.gpx(Sample.point(inner)))
        #expect(point.speed == 3 && point.course == 30)
    }

    @Test(arguments: ["2026-05-01", "2026-05-01 08:00:00Z", "   \n ", "2026-05-01T-8:00:00Z"])
    func anUnreadableTimeIsSkippedAndCounted(text: String) throws {
        let body = Sample.point(Sample.time) + Sample.point("<time>\(text)</time>")
        let result = try Sample.read(Data(Sample.gpx(body).utf8))
        #expect(result.skipped == 1 && result.tracks.first?.count == 1)
    }

    @Test func anUnreadableTimeBesideAVendorTimeIsSkippedAndCounted() throws {
        let both = "<time>x</time><time xmlns=\"urn:v\">2026-05-01T09:00:00Z</time>"
        let result = try Sample.read(Data(Sample.gpx(Sample.point(Sample.time) + Sample.point(both)).utf8))
        #expect(result.skipped == 1 && result.tracks.first?.count == 1)
    }

    @Test(arguments: [
        ("2026-05-01T08:00:20Z+", 20.0), ("2026-5-1T8:0:0Z", 0), ("2026-05-01T08:00:00+25:00", 0),
        ("2026-05-01T08:00:60Z", 60), ("2026-04-31T08:00:00Z", 0), ("2026-05-00T32:00:00Z", 0)
    ])
    func aLooselyWrittenTimeRollsOver(text: String, after: Double) throws {
        let point = try Sample.only(Sample.gpx(Sample.point("<time>\(text)</time>")))
        #expect(point.timestamp.timeIntervalSince1970 == Sample.base + after)
    }

    @Test func textInCDATACounts() throws {
        let inner = "<time><![CDATA[2026-05-01T08:00:00Z]]></time><ele><![CDATA[ 12.5 ]]></ele>"
        let point = try Sample.only(Sample.gpx(Sample.point(inner)))
        #expect(point.timestamp.timeIntervalSince1970 == Sample.base && point.altitude == 12.5)
    }
}

/// The files the reader refuses, and the near ones it accepts.
@Suite struct GPXReaderLimitTests {
    private static let file = Sample.gpx(Sample.point(Sample.time))
    private static let laughs = "<!DOCTYPE gpx [<!ENTITY a \"ha\"><!ENTITY b \"&a;&a;&a;&a;&a;\">"
        + "<!ENTITY c \"&b;&b;&b;&b;&b;\">]>"

    private static func expect(_ error: GPXImportError, _ data: Data) {
        #expect(throws: error) { try Sample.read(data) }
    }

    @Test(arguments: [
        "<!DOCTYPE gpx>", "<?xml version=\"1.0\"?>\n<!DOCTYPE gpx SYSTEM \"none.dtd\">", GPXReaderLimitTests.laughs,
        "<!-- - a > b -> <!DOCTYPE -->\n<!DOCTYPE gpx>", "\u{FEFF}<?note a > b?> <!DOCTYPE gpx>"
    ])
    func aDocumentTypeDeclarationIsRefused(prolog: String) {
        Self.expect(.notGPX, Data((prolog + Self.file).utf8))
    }

    @Test(arguments: [
        String.Encoding.utf16, .utf16BigEndian, .utf16LittleEndian, .utf32, .utf32BigEndian, .utf32LittleEndian
    ])
    func aDocumentTypeDeclarationInAWideEncodingIsRefused(encoding: String.Encoding) throws {
        Self.expect(.notGPX, try #require(("<!-- \u{2D00} -->\n<!DOCTYPE gpx>" + Self.file).data(using: encoding)))
    }

    @Test func theWordDoctypeInACommentOrCDATAIsAccepted() throws {
        let text = Sample.gpx(
            Sample.point(Sample.time + "<!-- <!DOCTYPE x> -->"), prolog: "<!-- <!DOCTYPE x> -->",
            metadata: "<desc><![CDATA[<!DOCTYPE x>]]></desc>")
        _ = try Sample.only(text)
    }

    private static func nested(_ count: Int) -> Data {
        let inner = String(repeating: "<a>", count: count) + String(repeating: "</a>", count: count)
        return Data(Sample.gpx(Sample.point(Sample.time + "<extensions>\(inner)</extensions>")).utf8)
    }

    /// The `extensions` element is at depth 5.
    @Test func nestingDeeperThan100IsRefused() throws {
        #expect(try Sample.read(Self.nested(60)).tracks.first?.count == 1)
        #expect(try Sample.read(Self.nested(95)).tracks.first?.count == 1)
        Self.expect(.notGPX, Self.nested(96))
    }

    @Test func aValueOverItsLimitIsRefused() throws {
        func file(bytes: Int) -> String {
            let head = "2026-05-01T08:00:00."
            let fraction = String(repeating: "0", count: bytes - head.utf8.count - 1)
            return Sample.gpx(Sample.point("<time>\(head)\(fraction)Z</time>"))
        }
        #expect(try Sample.only(file(bytes: 100_000)).timestamp.timeIntervalSince1970 == Sample.base)
        Self.expect(.notGPX, Data(file(bytes: 100_001).utf8))
    }

    @Test func textNobodyReadsHasNoLimit() throws {
        let desc = "<desc>\(String(repeating: "a", count: 2_000_000))</desc>"
        _ = try Sample.only(Sample.gpx(Sample.point(Sample.time + desc)))
    }

    @Test func aNamespaceNameOverItsLimitIsRefused() throws {
        func file(bytes: Int) -> String {
            let name = "urn:" + String(repeating: "a", count: bytes - 4)
            return Self.file.replacingOccurrences(of: "<gpx ", with: "<gpx xmlns:long=\"\(name)\" ")
        }
        _ = try Sample.only(file(bytes: 1_000))
        Self.expect(.namespacesTooLarge, Data(file(bytes: 1_001).utf8))
    }
}
