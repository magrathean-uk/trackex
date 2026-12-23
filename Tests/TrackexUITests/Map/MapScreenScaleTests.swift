#if os(iOS) || os(macOS)
import Foundation
import MapKit
import Testing
@testable import TrackexUI

/// The scale behind the tap radius, the detail level and the tile zoom is that of the screen, at every heading.
@Suite struct MapScreenScaleTests {
    private let perPoint = 32.0
    private let screen = (width: 390.0, height: 844.0)

    /// The map point under a screen point of a view turned by `degrees` around its centre.
    private func mapPoint(_ x: Double, _ y: Double, degrees: Double) -> MKMapPoint {
        let turn = degrees * .pi / 180
        let dx = (x - screen.width / 2) * perPoint, dy = (y - screen.height / 2) * perPoint
        let centre = MKMapPoint(CLLocationCoordinate2D(latitude: 51, longitude: 0))
        return MKMapPoint(x: centre.x + dx * cos(turn) - dy * sin(turn), y: centre.y + dx * sin(turn) + dy * cos(turn))
    }

    @Test(arguments: [0.0, 30, 45, 90, 180, 270])
    func theScaleDoesNotFollowTheHeading(degrees: Double) throws {
        let a = mapPoint(145, 422, degrees: degrees), b = mapPoint(245, 422, degrees: degrees)
        let scale = try #require(MapScreenScale.mapPointsPerPoint(from: a, to: b, screenDistance: 100))
        #expect(abs(scale - perPoint) < 0.001)
        #expect(RouteTileGeometry.dataZoom(for: MKZoomScale(1 / scale)) == RouteTileGeometry.dataZoom(for: MKZoomScale(1 / perPoint)))
    }

    @Test func acrossTheAntimeridianTheShortWayCounts() throws {
        let world = MKMapSize.world.width
        let a = MKMapPoint(x: world - 1_000, y: 5_000), b = MKMapPoint(x: 2_200, y: 5_000)
        let scale = try #require(MapScreenScale.mapPointsPerPoint(from: a, to: b, screenDistance: 100))
        #expect(abs(scale - 32) < 0.001)
    }

    @Test func placesThatTellNoScaleGiveNone() {
        let a = MKMapPoint(x: 1_000, y: 1_000), b = MKMapPoint(x: 1_100, y: 1_000)
        #expect(MapScreenScale.mapPointsPerPoint(from: a, to: a, screenDistance: 100) == nil)
        #expect(MapScreenScale.mapPointsPerPoint(from: a, to: b, screenDistance: 0) == nil)
    }
}
#endif
