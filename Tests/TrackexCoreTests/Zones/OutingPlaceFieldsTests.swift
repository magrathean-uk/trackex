import Foundation
import Testing
@testable import TrackexCore

/// The outing start in the watch's shareable log never carries a coordinate inside a zone (#213).
@Suite struct OutingPlaceFieldsTests {
    private let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 150)

    @Test func aPlaceInsideAZoneIsLoggedAsTheRadiusAlone() {
        let inside = Coordinate(latitude: 10.0005, longitude: -30)
        let fields = OutingPlaceFields.fields(phone: inside, zones: ZoneSet(circles: [zone]))
        #expect(fields == ["zone_radius_m": .double(150)])
    }

    @Test func aPlaceOutsideEveryZoneKeepsItsPosition() {
        let outside = Coordinate(latitude: 10.01, longitude: -30)
        let fields = OutingPlaceFields.fields(phone: outside, zones: ZoneSet(circles: [zone]))
        #expect(fields == ["phone_lat": .double(10.01), "phone_lon": .double(-30)])
        #expect(OutingPlaceFields.fields(phone: nil, zones: ZoneSet(circles: [zone])).isEmpty)
    }
}
