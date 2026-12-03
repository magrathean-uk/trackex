#if os(iOS) || os(macOS)
import MapKit

/// The neutral veil over base cartography (docs/design/DESIGN.md, "Base cartography"): one world-covering
/// overlay at the roads level, filled with `TrackexRoute.mapVeil`. Each map adds it once, before its route
/// overlay at the same level, so it draws above land cover and roads, below MapKit's labels and below the
/// routes. It has no outline, accessibility element or gesture, and it stays installed whatever the map shows.
public final class MapVeilOverlay: NSObject, MKOverlay {
    public var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 0, longitude: 0) }
    public var boundingMapRect: MKMapRect { .world }

    /// Adds the veil to `mapView` and returns it; call before adding the route overlay.
    @MainActor @discardableResult
    public static func install(on mapView: MKMapView) -> MapVeilOverlay {
        let overlay = MapVeilOverlay()
        mapView.addOverlay(overlay, level: .aboveRoads)
        return overlay
    }
}

/// Fills every tile it is asked for with `TrackexRoute.mapVeil`.
public final class MapVeilRenderer: MKOverlayRenderer, @unchecked Sendable {
    override public func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        context.setFillColor(TrackexRoute.mapVeil)
        context.fill(rect(for: mapRect))
    }
}

/// The world as one polygon for SwiftUI's `Map` (the Zones screen), whose content builder takes no
/// `MKOverlay`: corners every 90 degrees of longitude, so no edge is read as the short way round.
public enum MapVeilPolygon {
    public static let coordinates: [CLLocationCoordinate2D] = {
        let top = 85.0, bottom = -85.0
        let longitudes: [Double] = [-180, -90, 0, 90, 180]
        return longitudes.map { CLLocationCoordinate2D(latitude: top, longitude: $0) }
            + longitudes.reversed().map { CLLocationCoordinate2D(latitude: bottom, longitude: $0) }
    }()
}
#endif
