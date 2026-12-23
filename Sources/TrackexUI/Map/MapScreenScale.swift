#if os(iOS) || os(macOS)
import MapKit

/// How much map one point of the screen covers. `MKMapView.visibleMapRect` is the upright box around the view, which
/// is larger than the view itself while the map is turned, so the scale is measured between two places on screen: the
/// distance between them is the same at every heading.
public enum MapScreenScale {
    /// Map points per screen point from two places `screenDistance` screen points apart; nil when they give none. The
    /// world repeats east and west, so two places either side of the antimeridian are taken the short way round.
    static func mapPointsPerPoint(from a: MKMapPoint, to b: MKMapPoint, screenDistance: Double) -> Double? {
        let across = abs(a.x - b.x)
        let scale = hypot(min(across, abs(MKMapSize.world.width - across)), a.y - b.y) / screenDistance
        return scale.isFinite && scale > 0 ? scale : nil
    }
}

#if os(iOS)
extension MapScreenScale {
    /// Half the distance between the two places measured, in screen points: short enough to stay on the map when all
    /// of the world is in view.
    private static let reach: CGFloat = 50

    /// The scale of `mapView` now; nil before it has a size. The map is never pitched, so one scale holds everywhere.
    @MainActor
    public static func mapPointsPerPoint(of mapView: MKMapView) -> Double? {
        let bounds = mapView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let ends = [-reach, reach].map {
            mapView.convert(CGPoint(x: bounds.midX + $0, y: bounds.midY), toCoordinateFrom: mapView)
        }
        guard ends.allSatisfy(CLLocationCoordinate2DIsValid) else { return nil }
        return mapPointsPerPoint(from: MKMapPoint(ends[0]), to: MKMapPoint(ends[1]), screenDistance: Double(reach * 2))
    }
}
#endif
#endif
