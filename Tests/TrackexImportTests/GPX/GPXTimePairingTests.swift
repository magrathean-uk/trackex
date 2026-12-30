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

    @Test func aVendorTimeInsideAnExtensionDoesNotReplaceTheTime() throws {
        let ext = "<extensions><time>2026-05-01T08:00:09Z</time></extensions>"
        let body = Self.pt(1, "2026-05-01T08:00:00Z", inner: ext) + Self.pt(2, "2026-05-01T10:00:01+02:00")
        #expect(try Self.offsets(Self.gpx(version: "1.1", body: body)) == [0, 1])
    }

    // MARK: 2. One odd element does not switch correction off

    @Test func aVendorPointDirectlyInASegmentKeepsItsOwnTimeAndLeavesTheOthersCorrected() throws {
        // An unprefixed element outside the GPX namespace goes by its plain name, so this one is a point too.
        let body = Self.pt(1, "2026-05-01T10:00:00+02:00") + Self.vendorPoint + Self.pt(2, "2026-05-01T10:00:02+02:00")
        #expect(try Self.offsets(Self.gpx(version: "1.1", body: body)) == [0, 1, 2])
    }

    // MARK: 3. Two time children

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

    @Test func neighbouringMillisecondsStayDistinctInTheStore() async throws {
        let body = Self.pt(1, "2026-05-01T08:00:00.0004999Z") + Self.pt(2, "2026-05-01T08:00:00.001Z")
        let store = try PhoneStore.inMemory()
        let summary = try await GPXImporter(sink: store.pointSink)
            .importFile(Self.gpx(version: "1.1", body: body), fileID: "ms")
        #expect(summary.receipt.stored == 2 && summary.receipt.duplicates == 0)
    }
}
