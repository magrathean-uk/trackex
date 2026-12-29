import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// A timestamp of the right form that names no real date or time is refused with the Watch's own timestamp error.
@Suite struct WatchTimestampErrorTests {
    @Test(arguments: ["2026-02-30T10:20:00Z", "2026-13-01T10:20:00Z", "2026-06-16T25:20:00Z"])
    func anImpossibleDateNamesTheTimestamp(stamp: String) throws {
        let point = Point(
            timestamp: Date(timeIntervalSince1970: 1_781_605_200), utcOffsetMinutes: 0, latitude: 10, longitude: -30,
            altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: .watch)
        let valid = try #require(String(bytes: WatchPayloadCodec.encode(point), encoding: .utf8))
        let body = valid.replacingOccurrences(of: "2026-06-16T10:20:00Z", with: stamp)
        #expect(body != valid)
        #expect(throws: WatchPayloadError("timestamp \(stamp) is not a real UTC date and time")) {
            try WatchPayloadCodec.decodePoint(Data(body.utf8))
        }
    }
}
