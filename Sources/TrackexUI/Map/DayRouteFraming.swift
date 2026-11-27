#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

/// What the Day camera may frame: only route that is drawn (#172). A zone or deleted area hides the route
/// inside it, so the hidden part must not pull the camera towards the place it hides.
public enum DayRouteFraming {
    /// Map-point bounds of the parts of `lines` outside every clip circle (`CircleClip`, the rule the zone
    /// filter uses), or `MKMapRect.null` when nothing is left to draw.
    public static func visibleBounds(of lines: [TrackLine], clipCircles: [ZoneCircle]) -> MKMapRect {
        lines.filter { $0.coordinates.count >= 2 }
            .flatMap { CircleClip.outside($0.coordinates, circles: clipCircles) }
            .joined()
            .reduce(MKMapRect.null) { rect, coordinate in
                let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
                return rect.union(MKMapRect(origin: point, size: MKMapSize(width: 0, height: 0)))
            }
    }
}
#endif
