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

/// An exported log holds no zone geometry and no position inside a zone, also for lines an older build wrote.
@Suite struct ZoneRedactionTests {
    private let zones = ZoneSet(circles: [ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 150)])

    @Test func oldZoneAndOutingLinesLoseTheirGeometry() throws {
        let zone = try fields(ZoneRedaction.redact(
            line("zone", ["transition": "enter", "lat": 10.0, "lon": -30.0, "radius_m": 150.0]), zones: zones))
        #expect(zone["lat"] == nil && zone["lon"] == nil)
        #expect(zone["radius_m"] as? Double == 150)
        let start = try fields(ZoneRedaction.redact(line("session", [
            "event": "outing_start", "phone_lat": 10.0004, "phone_lon": -30.0, "zone_lat": 10.0, "zone_lon": -30.0,
            "zone_radius_m": 150.0
        ]), zones: zones))
        #expect(start["zone_lat"] == nil && start["zone_lon"] == nil && start["phone_lat"] == nil && start["phone_lon"] == nil)
        #expect(start["zone_radius_m"] as? Double == 150)
    }

    @Test func aFixInsideAZoneLosesItsPositionAndOneOutsideKeepsIt() throws {
        let inside = try fields(ZoneRedaction.redact(line("fix", ["lat": 10.0005, "lon": -30.0, "kept": true]), zones: zones))
        #expect(inside["lat"] == nil && inside["lon"] == nil && inside["kept"] as? Bool == true)
        let outside = try fields(ZoneRedaction.redact(line("fix", ["lat": 10.01, "lon": -30.0]), zones: zones))
        #expect(outside["lat"] as? Double == 10.01)
    }

    @Test func aLineThatIsNotJSONIsDropped() {
        #expect(ZoneRedaction.redact(Data("not json".utf8), zones: zones).isEmpty)
    }
}
