import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

// What the GPX reader does, seen only through `GPXImporter`, so it holds whatever reads the XML.
// Coordinates are invented.

private enum Sample {
    /// 2026-05-01T08:00:00Z.
    static let base = 1_777_622_400.0
    static let gpx11 = "http://www.topografix.com/GPX/1/1"
    static let gpx10 = "http://www.topografix.com/GPX/1/0"
    static let time = "<time>2026-05-01T08:00:00Z</time>"

    static func text(_ body: String, version: String = "1.1") -> String {
        let ns = version == "1.1" ? gpx11 : gpx10
        return "<?xml version=\"1.0\"?><gpx version=\"\(version)\" creator=\"t\" xmlns=\"\(ns)\">\(body)</gpx>"
    }

    static func file(_ body: String, version: String = "1.1") -> Data { Data(text(body, version: version).utf8) }

    static func track(_ points: String) -> String { "<trk><trkseg>\(points)</trkseg></trk>" }

    static func point(_ inner: String, lat: String = "0.1", lon: String = "0.1") -> String {
        "<trkpt lat=\"\(lat)\" lon=\"\(lon)\">\(inner)</trkpt>"
    }

    static func timed(_ second: Int, lat: String = "0.1", inner: String = "") -> String {
        point("<time>2026-05-01T08:00:\(10 + second)Z</time>\(inner)", lat: lat)
    }

    static func parsed(_ data: Data) throws -> GPXImporter.Parsed {
        try GPXImporter.parseCounting(data, utcOffsetMinutes: { _ in -300 })
    }

    static func points(_ data: Data) throws -> [Point] {
        try GPXImporter.parse(data, utcOffsetMinutes: { _ in -300 }).flatMap { $0 }
    }

    /// The only point of a one-point file whose point holds a time and `inner`. With no neighbour, a speed or
    /// course the file does not give is -1.
    static func only(_ inner: String, version: String = "1.1") throws -> Point {
        let all = try points(file(track(point(time + inner)), version: version))
        #expect(all.count == 1)
        return try #require(all.first)
    }
}

@Suite struct GPXReaderStructureTests {
    @Test(arguments: ["1.1", "1.0"])
    func tracksAndSegmentsKeepFileOrderAndBreaks(version: String) throws {
        let first = "<trk><trkseg>\(Sample.timed(0, lat: "0.1"))\(Sample.timed(1, lat: "0.2"))</trkseg>"
            + "<trkseg></trkseg><trkseg>\(Sample.timed(2, lat: "0.3"))</trkseg></trk>"
        let second = "<trk><trkseg/><trkseg>\(Sample.timed(3, lat: "0.4"))\(Sample.timed(4, lat: "0.5"))"
            + "\(Sample.timed(5, lat: "0.6"))</trkseg></trk>"
        let data = Sample.file("<trk/>\(first)<trk><trkseg/></trk>\(second)", version: version)
        let result = try Sample.parsed(data)
        #expect(result.segments == 3 && result.skipped == 0)
        #expect(result.tracks.map { $0.map(\.latitude) } == [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6]])
        #expect(result.tracks.map { $0.map(\.breakBefore) } == [[true, false, true], [true, false, false]])
    }

    /// The misplaced points have no time, so one that counted would refuse the file.
    @Test(arguments: ["1.1", "1.0"])
    func pointsUnderAnotherParentDoNotCount(version: String) throws {
        let stray = Sample.point("", lat: "0.9")
        let inside = "<trk>\(stray)<extensions><trkseg>\(stray)</trkseg></extensions>"
            + "<trkseg><extensions>\(stray)</extensions><wrap>\(stray)</wrap>\(Sample.timed(0))</trkseg></trk>"
        let outside = "\(stray)<trkseg>\(stray)</trkseg><wpt lat=\"0.8\" lon=\"0.1\"/>"
            + "<rte><rtept lat=\"0.7\" lon=\"0.1\"/>\(stray)</rte><metadata>\(Sample.track(stray))</metadata>"
            + "<extensions>\(Sample.track(stray))</extensions><wrap><trkseg>\(stray)</trkseg></wrap>"
        let result = try Sample.parsed(Sample.file(outside + inside, version: version))
        #expect(result.segments == 1 && result.skipped == 0)
        #expect(result.tracks.map { $0.map(\.latitude) } == [[0.1]])
    }

    @Test func wellFormedXMLThatIsNotGPXHasNoTrackPoints() {
        let kml = "<?xml version=\"1.0\"?><kml xmlns=\"http://www.opengis.net/kml/2.2\"><Document><Placemark>"
            + "<LineString><coordinates>0.1,0.1 0.2,0.2</coordinates></LineString></Placemark></Document></kml>"
        #expect(throws: GPXImportError.noTrackPoints) { try Sample.points(Data(kml.utf8)) }
    }

    @Test(arguments: ["1.1", "1.0"])
    func aLargeFileKeepsEveryPointInOrder(version: String) throws {
        let perTrack = 5_000
        let body: String = (0..<4).map { (t: Int) -> String in
            let points: String = (t * perTrack..<(t + 1) * perTrack).map { (i: Int) -> String in
                let seconds = 8 * 3600 + i
                let clock = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                return Sample.point("<time>2026-05-01T\(clock)Z</time>", lat: "\(10 + Double(i) * 0.00001)", lon: "-30")
            }.joined()
            return Sample.track(points)
        }.joined()
        let result = try Sample.parsed(Sample.file(body, version: version))
        #expect(result.segments == 4 && result.skipped == 0)
        #expect(result.tracks.map(\.count) == [perTrack, perTrack, perTrack, perTrack])
        let all = result.tracks.flatMap { $0 }
        #expect(all.first?.latitude == 10 && all.first?.timestamp.timeIntervalSince1970 == Sample.base)
        #expect(all.last?.latitude == 10 + 19_999.0 * 0.00001 && all.last?.longitude == -30)
        #expect(all.last?.timestamp.timeIntervalSince1970 == Sample.base + 19_999)
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.timestamp < $1.timestamp })
    }
}

@Suite struct GPXReaderValueTests {
    private static let positionless = [
        "<trkpt lon=\"0.1\"/>", "<trkpt lat=\"0.5\"/>", "<trkpt lat=\"north\" lon=\"0.1\"/>",
        "<trkpt lat=\" 0.5\" lon=\"0.1\"/>", "<trkpt lat=\"0.5\" lon=\"0.1 \"/>", "<trkpt lat=\"\" lon=\"0.1\"/>"
    ]

    @Test(arguments: ["1.1", "1.0"])
    func pointsWithoutAPositionAreCountedAndTheirMissingTimeIsNot(version: String) throws {
        let speed: (Int) -> String = { n in
            version == "1.0" ? "<speed>\(n)</speed>" : "<extensions><speed>\(n)</speed></extensions>"
        }
        let body = Sample.timed(0, inner: speed(3)) + Self.positionless.joined() + Sample.timed(1, inner: speed(4))
        let result = try Sample.parsed(Sample.file(Sample.track(body), version: version))
        #expect(result.skipped == Self.positionless.count)
        #expect(result.tracks.first?.map(\.speed) == [3, 4])
    }

    @Test(arguments: ["1.1", "1.0"])
    func aFileOfOnlyPositionlessPointsHasNoTrackPoints(version: String) {
        let data = Sample.file(Sample.track(Self.positionless.joined()), version: version)
        #expect(throws: GPXImportError.noTrackPoints) { try Sample.points(data) }
    }

    @Test(arguments: ["1.1", "1.0"])
    func elevationIsTheLastElevationThatIsANumberOrNone(version: String) throws {
        #expect(try Sample.only("<ele>\r\n\t 12.5 \n</ele>", version: version).altitude == 12.5)
        #expect(try Sample.only("<ele>high</ele>", version: version).altitude == nil)
        #expect(try Sample.only("<ele/>", version: version).altitude == nil)
        #expect(try Sample.only("<ele>1</ele><ele>2</ele>", version: version).altitude == 2)
        #expect(try Sample.only("<ele>1</ele><ele>x</ele>", version: version).altitude == nil)
    }

    @Test func version10SpeedAndCourseAreTheLastDirectChildren() throws {
        let trimmed = try Sample.only("<speed>\n 3 \n</speed><course>\n 30 \n</course>", version: "1.0")
        #expect(trimmed.speed == 3 && trimmed.course == 30)
        let last = try Sample.only(
            "<speed>3</speed><course>30</course><speed>4</speed><course>40</course>", version: "1.0")
        #expect(last.speed == 4 && last.course == 40)
        let unreadable = try Sample.only(
            "<speed>3</speed><course>30</course><speed>x</speed><course/>", version: "1.0")
        #expect(unreadable.speed == -1 && unreadable.course == -1)
    }

    @Test func version10SpeedAndCourseInsideExtensionsAreIgnored() throws {
        let point = try Sample.only("<extensions><speed>9</speed><course>90</course></extensions>", version: "1.0")
        #expect(point.speed == -1 && point.course == -1)
    }

    @Test(arguments: ["1.1", "1.0"])
    func theLastTimeElementWinsEvenWhenItCannotBeRead(version: String) throws {
        let empty = Sample.file(Sample.track(Sample.point(Sample.time + "<time/>")), version: version)
        #expect(throws: GPXImportError.missingTime(count: 1)) { try Sample.points(empty) }
        let garbage = Sample.point(Sample.time + "<time>garbage</time>", lat: "0.2")
        let result = try Sample.parsed(Sample.file(Sample.track(Sample.timed(0) + garbage), version: version))
        #expect(result.skipped == 1 && result.tracks.first?.map(\.latitude) == [0.1])
    }

    @Test(arguments: ["1.1", "1.0"])
    func everyMissingTimeIsCounted(version: String) {
        let body = Sample.track(Sample.point("<time/>") + Sample.timed(0) + Sample.point(""))
            + Sample.track(Sample.point("<time></time>"))
        #expect(throws: GPXImportError.missingTime(count: 3)) {
            try Sample.points(Sample.file(body, version: version))
        }
    }
}

@Suite struct GPXReaderExtensionTests {
    private static func extended(_ inner: String) throws -> Point {
        try Sample.only("<extensions>\(inner)</extensions>")
    }

    @Test func nestedSpeedAndCourseUnderAnyPrefixAreRead() throws {
        let ns = "xmlns:gpxtpx=\"urn:tpx\""
        let point = try Self.extended(
            "<gpxtpx:TrackPointExtension \(ns)><gpxtpx:speed>\n 5 \n</gpxtpx:speed>"
                + "<gpxtpx:course>\n 50 \n</gpxtpx:course></gpxtpx:TrackPointExtension>")
        #expect(point.speed == 5 && point.course == 50)
    }

    @Test func theFirstNumberInDocumentOrderWins() throws {
        let point = try Self.extended(
            "<a><deep><speed>2</speed><course>20</course></deep></a><speed>7</speed><course>70</course>")
        #expect(point.speed == 2 && point.course == 20)
        let outer = try Self.extended("<speed>3<speed>4</speed></speed><course>30<course>40</course></course>")
        #expect(outer.speed == 3 && outer.course == 30)
    }

    @Test func anElementThatIsNotANumberIsPassedOverAndItsChildrenAreRead() throws {
        let point = try Self.extended("<speed>fast<speed>4</speed></speed><course><course>40</course></course>")
        #expect(point.speed == 4 && point.course == 40)
        let sibling = try Self.extended("<speed>fast</speed><speed>6</speed>")
        #expect(sibling.speed == 6 && sibling.course == -1)
    }

    @Test(arguments: ["<extensions/>", "<extensions></extensions>", "<extensions><name>x</name></extensions>"])
    func onlyTheLastExtensionsChildGivesSpeedAndCourse(last: String) throws {
        let first = "<extensions><speed>3</speed><course>30</course></extensions>"
        let point = try Sample.only(first + last)
        #expect(point.speed == -1 && point.course == -1)
        let replaced = try Sample.only(first + "<extensions><speed>8</speed><course>80</course></extensions>")
        #expect(replaced.speed == 8 && replaced.course == 80)
    }

    @Test func version11DirectSpeedAndCourseAreIgnored() throws {
        let point = try Sample.only("<speed>9</speed><course>90</course>")
        #expect(point.speed == -1 && point.course == -1)
    }

    private static let trackex = "xmlns:tx=\"https://trackex.app/gpx/1\""

    private static func offset(_ text: String) -> String { "<tx:offset \(trackex)>\(text)</tx:offset>" }

    @Test(arguments: ["1.1", "1.0"])
    func theLastValidOffsetWinsAcrossExtensions(version: String) throws {
        let inner = "<extensions>\(Self.offset("60"))\(Self.offset("\n 120 \n"))</extensions>"
            + "<extensions>\(Self.offset("x"))\(Self.offset("841"))</extensions>"
        #expect(try Sample.only(inner, version: version).utcOffsetMinutes == 120)
        let later = "<extensions>\(Self.offset("60"))</extensions><extensions>\(Self.offset("180"))</extensions>"
        #expect(try Sample.only(later, version: version).utcOffsetMinutes == 180)
        let kept = "<extensions>\(Self.offset("60"))</extensions><extensions/>"
        #expect(try Sample.only(kept, version: version).utcOffsetMinutes == 60)
    }

    @Test(arguments: [
        "<extensions><wrap>\(Self.offset("60"))</wrap></extensions>",
        Self.offset("60"),
        "<extensions><o:offset xmlns:o=\"urn:other\">60</o:offset></extensions>",
        "<extensions><offset>60</offset></extensions>"
    ])
    func anOffsetElsewhereOrOfAnotherNamespaceIsIgnored(inner: String) throws {
        #expect(try Sample.only(inner).utcOffsetMinutes == -300)
    }
}

@Suite struct GPXReaderLenientTimeTests {
    /// Texts the strict reader refuses that hold all six numbers, with their instants.
    private static let forms: [(String, Double)] = [
        ("2026-5-1T8:0:0Z", Sample.base),
        ("2026-05-01T 8: 0: 0Z", Sample.base),
        ("2026-05-01T08:00:00.Z", Sample.base),
        ("2026-05-01T08:00:00Zjunk", Sample.base),
        ("2026-05-01T08:00:00+25:00", Sample.base),
        ("2026-05-01T08:00:00+02:60", Sample.base),
        ("2026-05-01T08:00:60Z", Sample.base + 60),
        ("2026-05-01T08:75:00Z", Sample.base + 4_500),
        ("2026-05-01T25:00:00Z", Sample.base + 61_200),
        ("2026-13-01T08:00:00Z", 1_798_790_400),
        ("2026-02-29T08:00:00Z", 1_772_352_000),
        ("2026-02-30T08:00:00Z", 1_772_438_400)
    ]

    @Test(arguments: ["1.1", "1.0"])
    func sixNumbersAreReadAsUTCAndRolledOver(version: String) throws {
        for (text, expected) in Self.forms {
            let data = Sample.file(Sample.track(Sample.point("<time>\(text)</time>")), version: version)
            let result = try Sample.parsed(data)
            #expect(result.skipped == 0, "\(text)")
            #expect(result.tracks.first?.map(\.timestamp.timeIntervalSince1970) == [expected], "\(text)")
        }
    }

    @Test(arguments: ["1.1", "1.0"])
    func aLenientTimeOutsideTheRangeIsSkipped(version: String) throws {
        for text in ["1980-5-1T8:0:0Z", "2101-1-1T0:0:0Z"] {
            let body = Sample.timed(0) + Sample.point("<time>\(text)</time>", lat: "0.2")
            let result = try Sample.parsed(Sample.file(Sample.track(body), version: version))
            #expect(result.skipped == 1 && result.tracks.first?.map(\.latitude) == [0.1], "\(text)")
        }
    }
}

@Suite struct GPXReaderXMLTests {
    private static func document(_ version: String) -> String {
        let speed = version == "1.0" ? "<speed>3</speed>" : "<extensions><speed>3</speed></extensions>"
        return Sample.text(Sample.track(Sample.timed(0, inner: speed) + Sample.timed(1, inner: speed)), version: version)
    }

    private static func expectBoth(_ data: Data, _ note: String = "") throws {
        let points = try Sample.points(data)
        #expect(points.map { $0.timestamp.timeIntervalSince1970 - Sample.base } == [10, 11], "\(note)")
        #expect(points.map(\.speed) == [3, 3], "\(note)")
    }

    @Test(arguments: ["1.1", "1.0"])
    func aCutFileIsNotGPX(version: String) {
        let whole = Data(Self.document(version).utf8)
        let lengths = [0, 1, 10, whole.count / 4, whole.count / 2, whole.count - 20, whole.count - 6, whole.count - 1]
        for length in lengths {
            #expect(throws: GPXImportError.notGPX, "\(length) bytes") { try Sample.points(Data(whole.prefix(length))) }
        }
    }

    @Test(arguments: ["junk", "<gpx/>", "</gpx>", "<"])
    func junkAfterTheDocumentIsNotGPX(junk: String) {
        let data = Data((Self.document("1.1") + junk).utf8)
        #expect(throws: GPXImportError.notGPX) { try Sample.points(data) }
    }

    @Test(arguments: [
        "<gpx><trk><trkseg></trk></trkseg></gpx>",
        "<gpx><trk><trkseg><trkpt lat=\"0.1\" lon=\"0.1\"></trkseg></trk></gpx>",
        "<gpx></GPX>"
    ])
    func mismatchedTagsAreNotGPX(text: String) {
        #expect(throws: GPXImportError.notGPX) { try Sample.points(Data(text.utf8)) }
    }

    @Test(arguments: ["1.1", "1.0"])
    func commentsAndProcessingInstructionsChangeNothing(version: String) throws {
        let note = "<!-- note --><?app keep?>"
        let speed = version == "1.0" ? "<speed>\(note)3</speed>" : "<extensions>\(note)<speed>3\(note)</speed></extensions>"
        let body = [0, 1].map { second in
            Sample.point(
                "\(note)<time>2026-05-01T08:\(note)00:1\(second)<?pi x?>Z</time>\(note)\(speed)"
                    + "<ele>1<!-- c -->2.5</ele>\(note)")
        }.joined(separator: note)
        let text = Sample.text("\(note)<trk>\(note)<trkseg>\(note)\(body)</trkseg>\(note)</trk>", version: version)
            .replacingOccurrences(of: "?><gpx ", with: "?>\(note)<gpx ") + note
        try Self.expectBoth(Data(text.utf8))
        #expect(try Sample.points(Data(text.utf8)).map(\.altitude) == [12.5, 12.5])
    }

    @Test(arguments: ["1.1", "1.0"])
    func characterReferencesInATimeAreResolved(version: String) throws {
        let text = Self.document(version).replacingOccurrences(of: "2026-05-01", with: "2026&#45;05&#x2D;01")
        try Self.expectBoth(Data(text.utf8))
    }

    @Test(arguments: ["1.1", "1.0"])
    func aByteOrderMarkAndWindowsLineEndsAreRead(version: String) throws {
        let mark = Data([0xEF, 0xBB, 0xBF])
        try Self.expectBoth(mark + Data(Self.document(version).utf8), "byte order mark")
        let lines = Self.document(version).replacingOccurrences(of: "><", with: ">\r\n<")
            .replacingOccurrences(of: "<time>", with: "<time>\r\n")
            .replacingOccurrences(of: "</time>", with: "\r\n</time>")
        try Self.expectBoth(Data(lines.utf8), "line ends")
    }

    @Test func aUTF16FileIsRead() throws {
        let text = Self.document("1.1")
            .replacingOccurrences(of: "<?xml version=\"1.0\"?>", with: "<?xml version=\"1.0\" encoding=\"UTF-16\"?>")
        let native = try #require(text.data(using: .utf16))
        try Self.expectBoth(native, "with the platform's byte order")
        let big = try #require(text.data(using: .utf16BigEndian))
        try Self.expectBoth(Data([0xFE, 0xFF]) + big, "big endian")
    }
}

@Suite struct GPXReaderPrefixedTests {
    private static func prefixed(_ version: String, points: String) -> Data {
        let ns = version == "1.1" ? Sample.gpx11 : Sample.gpx10
        let vendor = "<v:trk><v:trkseg><v:trkpt lat=\"0.9\" lon=\"0.9\"/></v:trkseg></v:trk>"
        return Data(
            ("<?xml version=\"1.0\"?><g:gpx xmlns:g=\"\(ns)\" xmlns:v=\"urn:vendor\" "
                + "xmlns:tx=\"https://trackex.app/gpx/1\" version=\"\(version)\" creator=\"t\">\(vendor)"
                + "<g:trk><g:trkseg><v:trkpt lat=\"0.8\" lon=\"0.8\"/>\(points)</g:trkseg></g:trk></g:gpx>").utf8)
    }

    private static func point(_ inner: String) -> String {
        "<g:trkpt lat=\"0.1\" lon=\"0.1\"><g:time>2026-05-01T08:00:00Z</g:time>"
            + "<v:time>2026-05-01T09:00:00Z</v:time><v:ele>99</v:ele><g:ele>5</g:ele>\(inner)</g:trkpt>"
    }

    private static func only(_ data: Data) throws -> Point {
        let points = try Sample.points(data)
        #expect(points.count == 1)
        let point = try #require(points.first)
        #expect(point.latitude == 0.1 && point.altitude == 5)
        #expect(point.timestamp.timeIntervalSince1970 == Sample.base)
        return point
    }

    @Test func aPrefixed11FileReadsVendorExtensions() throws {
        let inner = "<g:speed>9</g:speed><g:extensions><v:data><v:speed>5</v:speed><v:course>50</v:course></v:data>"
            + "<tx:offset>60</tx:offset></g:extensions>"
        let point = try Self.only(Self.prefixed("1.1", points: Self.point(inner)))
        #expect(point.speed == 5 && point.course == 50 && point.utcOffsetMinutes == 60)
    }

    @Test func aPrefixed10FileReadsOnlyItsDirectSpeedAndCourse() throws {
        let inner = "<g:speed>3</g:speed><g:course>30</g:course><v:speed>9</v:speed><v:course>90</v:course>"
            + "<g:extensions><v:speed>8</v:speed></g:extensions>"
        let point = try Self.only(Self.prefixed("1.0", points: Self.point(inner)))
        #expect(point.speed == 3 && point.course == 30 && point.utcOffsetMinutes == -300)
    }
}
