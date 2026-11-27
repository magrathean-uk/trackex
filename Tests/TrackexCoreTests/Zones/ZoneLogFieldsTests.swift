import Foundation
import Testing
@testable import TrackexCore

/// Watch log fields never carry zone geometry or a position inside a zone (round 2 blocker 3).
@Suite struct ZoneLogFieldsTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 150)
    private var zones: ZoneSet { ZoneSet(circles: [zone]) }

    @Test func aPositionInsideAZoneIsLoggedAsItsDepthAlone() throws {
        let fields = ZoneLogFields.position(Coordinate(latitude: 10.0005, longitude: -30), zones: zones)
        #expect(fields["lat"] == nil && fields["lon"] == nil)
        guard case let .double(edge)? = fields["zone_edge_m"] else { Issue.record("no zone_edge_m"); return }
        #expect(edge < 0 && edge > -150)
    }

    @Test func aPositionOutsideKeepsItsCoordinatesAndItsDistanceToTheEdge() {
        let fields = ZoneLogFields.position(Coordinate(latitude: 10.01, longitude: -30), zones: zones)
        #expect(fields["lat"] == .double(10.01) && fields["lon"] == .double(-30))
        guard case let .double(edge)? = fields["zone_edge_m"] else { Issue.record("no zone_edge_m"); return }
        #expect(edge > 900 && edge < 1100)
        #expect(ZoneLogFields.position(Coordinate(latitude: 1, longitude: 1), zones: ZoneSet(circles: []))["zone_edge_m"] == nil)
    }

    @Test func aZoneTransitionCarriesTheRadiusAlone() {
        #expect(ZoneLogFields.transition(zone) == ["radius_m": .double(150)])
    }
}
