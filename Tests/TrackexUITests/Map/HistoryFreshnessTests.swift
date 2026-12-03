import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

@Suite("History freshness")
struct HistoryFreshnessTests {
    private let at = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("A slow hub is read as catching up, not unreachable")
    func catchingUp() {
        let slow = HistoryFreshness(origin: .cache, fetchedAt: at, cause: .slow)
        let saved = HistoryFreshness(origin: .cache, fetchedAt: at)
        #expect(slow.isSavedCopy && slow.hubIsCatchingUp)
        #expect(saved.isSavedCopy && !saved.hubIsCatchingUp)
        #expect(!HistoryFreshness(origin: .hub, fetchedAt: at).isSavedCopy)
    }

    @Test("The base-map veil is surfaceRaised at half opacity")
    func veil() throws {
        let components = try #require(TrackexRoute.mapVeil.components)
        #expect(abs(components[0] - 0x13 / 255) < 0.001)
        #expect(abs(components[1] - 0x15 / 255) < 0.001)
        #expect(abs(components[2] - 0x18 / 255) < 0.001)
        #expect(TrackexRoute.mapVeil.alpha == 0.5)
        #expect(TrackexOpacity.mapVeil == 0.5)
        #expect(MKMapRectEqualToRect(MapVeilOverlay().boundingMapRect, .world))
        #expect(MapVeilPolygon.coordinates.count == 10)
        #expect(Set(MapVeilPolygon.coordinates.map(\.longitude)) == [-180, -90, 0, 90, 180])
    }
}
