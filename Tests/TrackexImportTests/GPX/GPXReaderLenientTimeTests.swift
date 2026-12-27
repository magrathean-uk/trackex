import Foundation
import Testing
@testable import TrackexImport

// What becomes of a GPX time the strict reader refuses, seen only through `GPXImporter`. Coordinates are invented.

private enum Sample {
    /// 2026-05-01T08:00:00Z.
    static let base = 1_777_622_400.0

    static func file(_ body: String, version: String) -> Data {
        let ns = "http://www.topografix.com/GPX/1/\(version == "1.1" ? "1" : "0")"
        return Data("<?xml version=\"1.0\"?><gpx version=\"\(version)\" creator=\"t\" xmlns=\"\(ns)\">\(body)</gpx>".utf8)
    }

    static func track(_ points: String) -> String { "<trk><trkseg>\(points)</trkseg></trk>" }

    static func point(_ inner: String, lat: String = "0.1") -> String {
        "<trkpt lat=\"\(lat)\" lon=\"0.1\">\(inner)</trkpt>"
    }

    static func timed(_ second: Int) -> String { point("<time>2026-05-01T08:00:\(10 + second)Z</time>") }

    static func parsed(_ data: Data) throws -> GPXImporter.Parsed {
        try GPXImporter.parseCounting(data, utcOffsetMinutes: { _ in -300 })
    }
}

@Suite struct GPXReaderLenientTimeTests {
    /// Texts the strict reader refuses that hold all six numbers, with their instants.
    private static let forms: [(String, Double)] = [
        ("2026-5-1T8:0:0Z", Sample.base),
        ("2026-05-01T 8: 0: 0Z", Sample.base),
        ("2026-05-01T08:00:00.Z", Sample.base),
        ("2026-05-01T08:00:00Zjunk", Sample.base),
        ("2026-05-01T08:00:00 Z", Sample.base),
        ("2026-05-01T08:00:00z", Sample.base),
        ("2026-05-01T08:00:00Z[UTC]", Sample.base),
        ("2026-5-1T8:0:0", Sample.base),
        ("2026-05-01T08:00:60.5Z", Sample.base + 60),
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

    /// An offset the strict reader refuses must not be dropped: the point would be hours off, or on a wrong day.
    @Test(arguments: ["1.1", "1.0"])
    func aTimeWithAnUnreadableOffsetIsSkippedAndCounted(version: String) throws {
        for text in [
            "2026-05-01T00:30:00+02:00[Europe/Madrid]", "2026-05-01T00:30:00 +02:00", "2026-05-01T00:30:00.5 +02:00",
            "2026-05-01T00:30:00,5 -05:00", "2026-05-01T00:30:00+25:00", "2026-05-01T00:30:00+02:60",
            "2026-05-01T00:30:60+02:00", "2026-5-1T0:30:0+2:00", "2026-05-01T00:30:00\u{2212}05:00",
            "2026-05-01T00:30:00 CEST", "2026-05-01T00:30:00[Europe/Madrid]"
        ] {
            let body = Sample.timed(0) + Sample.point("<time>\(text)</time>", lat: "0.2")
            let result = try Sample.parsed(Sample.file(Sample.track(body), version: version))
            #expect(result.skipped == 1 && result.tracks.first?.map(\.latitude) == [0.1], "\(text)")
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
