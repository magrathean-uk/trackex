#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

/// What the Day camera may frame: only route that is drawn (#172). A zone or deleted area hides the route
/// inside it, so the hidden part must not pull the camera towards the place it hides.
public enum DayRouteFraming {
    /// Map-point bounds of the parts of `lines` outside every clip circle (`CircleClip`, the rule the zone
    /// filter uses), or `MKMapRect.null` when nothing is left to draw.
    public static func visibleBounds(of lines: [TrackLine], clipCircles: [ZoneCircle]) -> MKMapRect {
        // The renderer's mask is the projected circle, larger than the planar one near the poles: a point it covers
        // is not drawn, so it cannot pull the camera either (round 2 review).
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let masks = clipCircles.map { circle in
            (centre: projection.point(for: circle.centre), radius: circle.radiusMetres * Double(projection.unitsPerMetre(across: circle)))
        }
        let width = Double(MKMapSize.world.width)
        func masked(_ c: Coordinate) -> Bool {
            let p = projection.point(for: c)
            return masks.contains { mask in
                [0, -width, width].contains { hypot(p.x - mask.centre.x - $0, p.y - mask.centre.y) < mask.radius }
            }
        }
        return lines.filter { $0.coordinates.count >= 2 }
            .flatMap { CircleClip.outside($0.coordinates, circles: clipCircles) }
            .joined()
            .filter { !masked($0) }
            .reduce(MKMapRect.null) { rect, coordinate in
                let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
                return rect.union(MKMapRect(origin: point, size: MKMapSize(width: 0, height: 0)))
            }
    }
}
#endif
