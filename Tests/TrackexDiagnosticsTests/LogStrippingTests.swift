import Foundation
import Testing
import TrackexCore
@testable import TrackexDiagnostics

private func line(_ kind: String, _ fields: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["t": "2026-11-27T00:00:00Z", "device": "watch", "kind": kind, "fields": fields])
}

private func fields(_ data: Data) throws -> [String: Any] {
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(object["fields"] as? [String: Any])
}

/// An exported log keeps no coordinate and no zone field on any line, whatever zones exist now (round 3 blocker 6).
@Suite struct LogStrippingTests {
    @Test func everyCoordinateAndZoneFieldGoesWithNoZonesDefined() throws {
        let fix = try fields(LogStripping.strip(line("fix", [
            "ts": 1, "lat": 10.0, "lon": -30.0, "zone_edge_m": 12.0, "speed": 1.5, "accuracy": 5.0
        ])))
        #expect(fix["lat"] == nil && fix["lon"] == nil && fix["zone_edge_m"] == nil)
        #expect(fix["speed"] as? Double == 1.5 && fix["accuracy"] as? Double == 5)

        let zone = try fields(LogStripping.strip(
            line("zone", ["transition": "enter", "radius_m": 150.0])))
        #expect(zone["radius_m"] == nil)
        #expect(zone["transition"] as? String == "enter")

        let start = try fields(LogStripping.strip(line("session", [
            "event": "outing_start", "phone_lat": 10.0, "phone_lon": -30.0, "zone_radius_m": 150.0
        ])))
        #expect(start.keys.sorted() == ["event"])
    }
}
