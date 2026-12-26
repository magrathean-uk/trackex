import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Raw `<time>` text must reach only real track points, and one odd element must not stop the rest
/// of the file being corrected. Coordinates are invented.
@Suite struct GPXTimePairingTests {
    /// 2026-05-01T08:00:00Z.
    private static let base = 1_777_622_400.0

    private static func gpx(version: String, body: String, extra: String = "") -> Data {
        let ns = version == "1.1" ? "http://www.topografix.com/GPX/1/1" : "http://www.topografix.com/GPX/1/0"
        return Data(
            ("<?xml version=\"1.0\"?><gpx version=\"\(version)\" creator=\"t\" xmlns=\"\(ns)\">"
                + "\(extra)<trk><trkseg>\(body)</trkseg></trk></gpx>").utf8)
    }

    private static func pt(_ n: Int, _ time: String?, inner: String = "") -> String {
        let t = time.map { "<time>\($0)</time>" } ?? ""
        return "<trkpt lat=\"0.\(n)\" lon=\"0.1\">\(t)\(inner)</trkpt>"
    }

    private static func offsets(_ data: Data) throws -> [Double] {
        let tracks = try GPXImporter.parse(data, utcOffsetMinutes: { _ in 0 })
        return tracks.flatMap { $0 }.map { $0.timestamp.timeIntervalSince1970 - base }
    }

    private static let vendorPoint = "<trkpt xmlns=\"urn:vendor\" lat=\"0.9\" lon=\"0.9\"><time>2026-05-01T08:00:01Z</time></trkpt>"

    // MARK: 1. Only real track points count

    @Test(arguments: ["1.1", "1.0"])
    func aVendorPointInsideAnExtensionDoesNotReplaceTheTime(version: String) throws {
        let ext = version == "1.1" ? "<extensions>\(Self.vendorPoint)</extensions>" : ""
        let body = Self.pt(1, "2026-05-01T08:00:00Z", inner: ext) + Self.pt(2, "2026-05-01T08:00:01Z")
        #expect(try Self.offsets(Self.gpx(version: version, body: body)) == [0, 1])
    }

    @Test func aVendorTimeInsideAnExtensionDoesNotReplaceTheTime() throws {
        let ext = "<extensions><time>2026-05-01T08:00:09Z</time></extensions>"
        let body = Self.pt(1, "2026-05-01T08:00:00Z", inner: ext) + Self.pt(2, "2026-05-01T10:00:01+02:00")
        #expect(try Self.offsets(Self.gpx(version: "1.1", body: body)) == [0, 1])
    }

    @Test func aVendorPointDoesNotMakeAnUntimedPointLookTimed() {
        let ext = "<extensions>\(Self.vendorPoint)</extensions>"
        let data = Self.gpx(version: "1.1", body: Self.pt(1, nil, inner: ext) + Self.pt(2, "2026-05-01T08:00:01Z"))
        #expect(throws: GPXImportError.missingTime(count: 1)) { try GPXImporter.parse(data) }
    }

    @Test(arguments: ["1.1", "1.0"])
    func waypointsRoutesAndMetadataDoNotCount(version: String) throws {
        let others = "<metadata><time>2026-05-01T08:00:09Z</time></metadata>"
            + "<wpt lat=\"0.5\" lon=\"0.5\"><time>2026-05-01T08:00:07Z</time></wpt>"
            + "<rte><rtept lat=\"0.6\" lon=\"0.6\"><time>2026-05-01T08:00:08Z</time></rtept></rte>"
        let body = Self.pt(1, "2026-05-01T10:00:00+02:00") + Self.pt(2, "2026-05-01T10:00:01+02:00")
        #expect(try Self.offsets(Self.gpx(version: version, body: body, extra: others)) == [0, 1])
    }

    // MARK: 2. One odd element does not switch correction off

    @Test func aVendorPointInASegmentExtensionLeavesTheOthersCorrected() throws {
        let body = Self.pt(1, "2026-05-01T10:00:00+02:00") + "<extensions>\(Self.vendorPoint)</extensions>"
            + Self.pt(2, "2026-05-01T10:00:01+02:00")
        #expect(try Self.offsets(Self.gpx(version: "1.1", body: body)) == [0, 1])
    }

    @Test(arguments: ["1.1", "1.0"])
    func aPointWithoutAPositionLeavesTheOthersCorrected(version: String) throws {
        let broken = "<trkpt lat=\"0.5\"><time>2026-05-01T08:00:09Z</time></trkpt>"
        let body = Self.pt(1, "2026-05-01T10:00:00+02:00") + broken + Self.pt(2, "2026-05-01T10:00:01+02:00")
        let data = Self.gpx(version: version, body: body)
        #expect(try Self.offsets(data) == [0, 1])
        #expect(try GPXImporter.parseCounting(data, utcOffsetMinutes: { _ in 0 }).skipped == 1, "the summary counts it")
    }

    @Test func aVendorPointDirectlyInASegmentKeepsItsOwnTimeAndLeavesTheOthersCorrected() throws {
        // An unprefixed element outside the GPX namespace goes by its plain name, so this one is a point too.
        let body = Self.pt(1, "2026-05-01T10:00:00+02:00") + Self.vendorPoint + Self.pt(2, "2026-05-01T10:00:02+02:00")
        #expect(try Self.offsets(Self.gpx(version: "1.1", body: body)) == [0, 1, 2])
    }

    @Test func version10SpeedSurvivesAVendorPointInAnExtensionLikeElement() throws {
        // 1.0 has no extensions element, but a vendor wrapper with a nested trkpt must not shift speeds.
        let wrapper = "<vendor>\(Self.vendorPoint)</vendor>"
        let body = Self.pt(1, "2026-05-01T08:00:00Z", inner: "<speed>3</speed>" + wrapper)
            + Self.pt(2, "2026-05-01T08:00:01Z", inner: "<speed>4</speed>")
        let points = try #require(GPXImporter.parse(Self.gpx(version: "1.0", body: body)).first)
        #expect(points.map(\.speed) == [3, 4])
    }

    // MARK: 3. Two time children

    @Test(arguments: ["1.1", "1.0"])
    func twoTimeChildrenKeepTheLastOne(version: String) throws {
        let body = "<trkpt lat=\"0.1\" lon=\"0.1\"><time>2026-05-01T08:00:00Z</time><time>2026-05-01T10:00:01+02:00</time></trkpt>"
            + Self.pt(2, "2026-05-01T08:00:02Z")
        #expect(try Self.offsets(Self.gpx(version: version, body: body)) == [1, 2])
    }

    // MARK: 4. Parser

    private static func parse(_ s: String) -> Double? { GPXTime.parse(s)?.timeIntervalSince1970 }

    @Test func endOfDayIsTheStartOfTheNextDay() {
        #expect(Self.parse("2026-05-01T24:00:00Z") == Self.base + 86_400 - 28_800)
        #expect(Self.parse("2025-12-31T24:00:00+02:00") == 1_767_218_400)
        #expect(Self.parse("2024-02-28T24:00:00Z") == 1_709_164_800)
        #expect(Self.parse("2026-05-01T24:00:00.000Z") == Self.base + 57_600)
        for bad in ["2026-05-01T24:00:01Z", "2026-05-01T24:01:00Z", "2026-05-01T24:00:00.5Z", "2026-05-01T25:00:00Z"] {
            #expect(Self.parse(bad) == nil, "\(bad)")
        }
    }

    @Test func offsetsBeyondFourteenHoursAreRejected() {
        #expect(Self.parse("2026-05-01T08:00:00+14:00") == Self.base - 50_400)
        #expect(Self.parse("2026-05-01T08:00:00-14:00") == Self.base + 50_400)
        #expect(Self.parse("2026-05-01T08:00:00+14") == Self.base - 50_400)
        for bad in ["+14:01", "-14:01", "+14:30", "-15:00", "+23:59"] {
            #expect(Self.parse("2026-05-01T08:00:00" + bad) == nil, "\(bad)")
        }
    }

    /// The store keeps `(seconds * 1000).rounded()`, so the decimal text must round the same way.
    private static func storeMs(_ s: String) -> Int64? {
        GPXTime.parse(s).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    @Test func fractionRoundsToTheMillisecondLikeTheDecimalText() {
        let whole = Int64(Self.base) * 1000
        #expect(Self.storeMs("2026-05-01T08:00:00.0004999Z") == whole)
        #expect(Self.storeMs("2026-05-01T08:00:00.0005Z") == whole + 1)
        #expect(Self.storeMs("2026-05-01T08:00:00.001Z") == whole + 1)
        #expect(Self.storeMs("2026-05-01T08:00:00.1234Z") == whole + 123)
        #expect(Self.storeMs("2026-05-01T08:00:00.9995Z") == whole + 1000)
        #expect(Self.storeMs("2026-05-01T08:00:00.99949999Z") == whole + 999)
        #expect(Self.storeMs("2026-05-01T08:00:00.5-05:30") == whole + 19_800_500)
    }

    @Test func aVeryLongFractionStillParsesAndOffsetsApply() {
        let ones = String(repeating: "1", count: 20_000)
        #expect(Self.storeMs("2026-05-01T08:00:00.\(ones)+02:00") == (Int64(Self.base) - 7200) * 1000 + 111)
        let nines = String(repeating: "9", count: 20_000)
        #expect(Self.storeMs("2026-05-01T08:00:00.\(nines)Z") == (Int64(Self.base) + 1) * 1000)
    }

    @Test func neighbouringMillisecondsStayDistinctInTheStore() async throws {
        let body = Self.pt(1, "2026-05-01T08:00:00.0004999Z") + Self.pt(2, "2026-05-01T08:00:00.001Z")
        let store = try PhoneStore.inMemory()
        let summary = try await GPXImporter(sink: store.pointSink)
            .importFile(Self.gpx(version: "1.1", body: body), fileID: "ms")
        #expect(summary.receipt.stored == 2 && summary.receipt.duplicates == 0)
    }
}
