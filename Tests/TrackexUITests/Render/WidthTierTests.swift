import CoreGraphics
import Foundation
import Testing
@testable import TrackexUI

/// M7 and A3: the all-time line keeps a constant on-screen width within a zoom tier, thinner at overview,
/// and has no halo below `TrackexRoute.haloMinimumZoom`.
@Suite struct WidthTierTests {
    @Test func tiersByMapKitZoom() {
        let overview = TrackexRoute.allTimeStroke(zoom: 8)
        let region = TrackexRoute.allTimeStroke(zoom: 12)
        let city = TrackexRoute.allTimeStroke(zoom: 15)
        #expect(overview == .init(coreWidth: 1.5, haloWidth: 0))
        #expect(region == .init(coreWidth: 2, haloWidth: 5))
        let cityHalo = TrackexRoute.allTimeLineWidth * TrackexRoute.haloWidthFactor
        #expect(city == .init(coreWidth: TrackexRoute.allTimeLineWidth, haloWidth: cityHalo))
        #expect(overview.coreWidth < region.coreWidth && region.coreWidth < city.coreWidth)
        #expect(TrackexRoute.allTimeMaximumReach == city.haloWidth)
    }

    @Test func noHaloBelowTheHaloZoomAndOneFromIt() {
        let edge = TrackexRoute.haloMinimumZoom
        #expect(TrackexRoute.allTimeStroke(zoom: edge - 0.01).haloWidth == 0)
        #expect(TrackexRoute.allTimeStroke(zoom: edge).haloWidth > 0)
        #expect(TrackexRoute.allTimeStroke(zoom: TrackexRoute.allTimeTierZooms.city - 0.01).coreWidth == 2)
        #expect(TrackexRoute.allTimeStroke(zoom: TrackexRoute.allTimeTierZooms.city).coreWidth == TrackexRoute.allTimeLineWidth)
    }

    @Test func zoomScaleMapsToMapKitZoom() {
        // Zoom scale 1 is MapKit zoom 20 (the world is 2^28 points over 256-point tiles).
        #expect(TrackexRoute.allTimeStroke(zoomScale: 1) == TrackexRoute.allTimeStroke(zoom: 20))
        #expect(TrackexRoute.allTimeStroke(zoomScale: pow(2, 10 - 20)) == TrackexRoute.allTimeStroke(zoom: 10))
        #expect(TrackexRoute.allTimeStroke(zoomScale: pow(2, 11 - 20)) == TrackexRoute.allTimeStroke(zoom: 11))
        #expect(TrackexRoute.allTimeStroke(zoomScale: 0) == TrackexRoute.allTimeStroke(zoom: 13))
    }
}
