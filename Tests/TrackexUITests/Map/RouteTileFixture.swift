import Foundation
import Testing
import TrackexCore

/// Payload v2 tiles for the map tests, laid out as the hub sends them and read by the real decoder, so no test runs on
/// a tile the hub could not send.
enum RouteTileFixture {
    /// The day index of a segment without a day and the speed bin of one without a speed.
    static let noDay = 0xFFFF
    static let noSpeed = 0xFF

    /// A tile of `[x1, y1, x2, y2, day index, speed bin]` segments, with the visits at the end when more than one. A
    /// payload the decoder refuses fails the test and gives a tile without segments.
    static func detail(
        _ key: RouteTileKey, days: [LocalDay], _ segments: [[Int]], sourceLocation: SourceLocation = #_sourceLocation
    ) -> RouteTile {
        do {
            return try RouteTilePayload.decode(payload(key, days: days, segments), for: key)
        } catch {
            Issue.record("the decoder refuses this tile: \(error)", sourceLocation: sourceLocation)
            return RouteTile(key: key, segments: Data(), days: [], stride: 12)
        }
    }

    static func detail(
        _ key: RouteTileKey, days: [String], _ segments: [[Int]], sourceLocation: SourceLocation = #_sourceLocation
    ) -> RouteTile {
        detail(key, days: days.map(MapFixture.day), segments, sourceLocation: sourceLocation)
    }

    private static func payload(_ key: RouteTileKey, days: [LocalDay], _ segments: [[Int]]) -> Data {
        var data = Data()
        func append(_ value: some FixedWidthInteger) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        for v in [2, 1, UInt32(key.z), UInt32(key.x), UInt32(key.y), UInt32(days.count)] { append(v) }
        for day in days { data.append(contentsOf: Array(day.description.utf8)) }
        append(UInt32(segments.count))
        for s in segments {
            for v in s[0..<4] { append(Int16(v)) }
            append(UInt16(s[4]))
            append(UInt8(s[5]))
            append(UInt8(s.count > 6 ? s[6] : 1))
        }
        return data
    }
}

@Suite struct RouteTileFixtureTests {
    private let key = RouteTileKey(z: 10, x: 5, y: 7)!

    @Test func aFixtureReadsBackWithItsDaysSpeedsAndVisits() {
        let newest = LocalDay("2026-06-14")!, older = LocalDay("2026-06-13")!
        let tile = RouteTileFixture.detail(key, days: [newest, older], [
            [10, -20, 30, 40, 0, 39],
            [50, 60, 513, 80, 1, RouteTileFixture.noSpeed, 3],
            [90, 100, 110, 120, RouteTileFixture.noDay, 101, 255]
        ])
        #expect(tile.key == key)
        #expect(tile.hasDetail)
        #expect(tile.days == [newest, older])
        #expect((0..<tile.segmentCount).map(tile.segment) == [
            RouteTileSegment(x1: 10, y1: -20, x2: 30, y2: 40), RouteTileSegment(x1: 50, y1: 60, x2: 513, y2: 80),
            RouteTileSegment(x1: 90, y1: 100, x2: 110, y2: 120)
        ])
        #expect((0..<tile.segmentCount).map(tile.day) == [newest, older, nil])
        #expect((0..<tile.segmentCount).map(tile.speedBin) == [39, nil, 101])
        // The byte itself: `weight` reads a zero as one visit.
        #expect((0..<tile.segmentCount).map { tile.segments[tile.segments.startIndex + $0 * 12 + 11] } == [1, 3, 255])
    }

    @Test func aFixtureTheHubCouldNotSendFailsItsTest() {
        withKnownIssue {
            #expect(RouteTileFixture.detail(key, days: ["2026-06-14"], [[10, 10, 20, 20, 0, 39, 0]]).segmentCount == 0)
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("the decoder refuses this tile") }
        }
    }
}
