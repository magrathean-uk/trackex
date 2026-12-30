import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Every ISO 8601 form a `<time>` can take must land on its true instant.
@Suite struct GPXTimeFormTests {
    /// 2026-05-01T08:00:00Z.
    private static let base = 1_777_622_400.0

    /// Offsets from `base`, in file order: Z, +02:00, -05:30, fraction with Z, fraction with offset,
    /// no designator (UTC), then two points inside one second.
    private static let expected: [Double] = [0, 10, 20, 30.25, 40.75, 50, 60.1, 60.6]

    @Test func parserAcceptsOnlyStrictISO8601() {
        func parse(_ s: String) -> Double? { GPXTime.parse(s)?.timeIntervalSince1970 }
        #expect(parse("2026-05-01T08:00:00Z") == Self.base)
        #expect(parse("  2026-05-01T08:00:00Z\n") == Self.base)
        #expect(parse("2026-05-01T08:00:00+0200") == Self.base - 7200)
        #expect(parse("2026-05-01T08:00:00+02") == Self.base - 7200)
        #expect(parse("2026-05-01T08:00:00.5-05:30") == Self.base + 19_800.5)
        #expect(parse("2026-05-01T08:00:00,5-05:30") == Self.base + 19_800.5)
        #expect(parse("2026-05-01T08:00:00,25Z") == Self.base + 0.25)
        #expect(parse("2026-05-01T08:00:00") == Self.base)
        #expect(parse("2024-02-29T00:00:00Z") == 1_709_164_800)
        for bad in [
            "", "garbage", "2026-05-01", "2026-05-01 08:00:00Z", "2026-13-01T08:00:00Z",
            "2026-02-29T08:00:00Z", "2026-05-01T24:00:01Z", "2026-05-01T08:60:00Z", "2026-05-01T08:00:60Z",
            "2026-05-01T08:00:00.Z", "2026-05-01T08:00:00,Z", "2026-05-01T08:00:00.,5Z",
            "2026-05-01T08:00:00+25:00", "2026-05-01T08:00:00+02:60",
            "2026-05-01T08:00:00Zjunk", "2026-05-01T08:00Z"
        ] {
            #expect(parse(bad) == nil, "\(bad)")
        }
    }
}
