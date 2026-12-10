#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

/// A2: the way back to the routes. When no route is in view the map offers a small "Show My Routes" control
/// that frames the whole history (the first fit's framing), not the owner's position: the history map has no
/// locate-me control (DESIGN.md, "Pure Map").
public enum MapRoutesReturn {
    /// Whether the control shows: there is history (`routeBounds` not null) and none of it is in view, either
    /// because the view is outside the history's box or because what is drawn there is known to be empty
    /// (`drawnInView` false; nil while that is not known yet, a tile still loading, so the control waits).
    public static func shows(visible: MKMapRect, routeBounds: MKMapRect, drawnInView: Bool?) -> Bool {
        guard !routeBounds.isNull, !visible.isNull, visible.width > 0 else { return false }
        if !visible.intersects(routeBounds) { return true }
        return drawnInView == false
    }
}

extension MapModel {
    /// Frames every route again (A2's "Show My Routes").
    public func showMyRoutes() { framingRequest += 1 }
}

extension MapOverlayDriver {
    /// The box around every route the map draws now: the tile summary's with what the phone strokes itself while
    /// tiles draw the routes, otherwise the lines the glow overlay draws. Null without routes.
    public func routeBounds(_ model: MapModel) -> MKMapRect {
        model.drawsFromTiles ? Self.tileModeBounds(model) : currentContent.bounds
    }

    /// Whether any route is drawn in `rect` at `zoomScale`: true when a line the phone strokes or a segment of a
    /// tile under it is there, false when every tile under it is in memory and none of its segments is drawn in
    /// `rect` (outside it, or under a zone; APP-12) and no line reaches it, nil when that is not known (a tile not
    /// loaded yet, or too many tiles to look at).
    public func routesDrawn(in rect: MKMapRect, zoomScale: MKZoomScale, model: MapModel) -> Bool? {
        if !currentContent.tracks(intersecting: rect).isEmpty { return true }
        guard model.drawsFromTiles, let tiles = model.routeTiles else { return false }
        let keys = RouteTileGeometry.keys(in: rect, zoom: RouteTileGeometry.dataZoom(for: zoomScale))
        guard !keys.isEmpty else { return nil }
        let clipCircles = model.clipCircles
        var known = true
        for key in keys {
            guard let tile = tiles.cachedTile(key) else {
                known = false
                continue
            }
            if tile.segmentCount > 0, Self.drawsSegment(of: tile, in: rect, clipCircles: clipCircles) { return true }
        }
        return known ? false : nil
    }

    /// Whether a segment of `tile` reaching `rect` keeps a part outside every clip circle, as the renderer draws it.
    static func drawsSegment(of tile: RouteTile, in rect: MKMapRect, clipCircles: [ZoneCircle]) -> Bool {
        let path = RouteTileGeometry.path(of: tile, within: rect, padding: 0, origin: MKMapPoint(x: 0, y: 0))
        guard !path.isEmpty else { return false }
        guard !clipCircles.isEmpty else { return true }
        var drawn = false
        var start: CGPoint?
        path.applyWithBlock { element in
            guard !drawn else { return }
            switch element.pointee.type {
            case .moveToPoint:
                start = element.pointee.points[0]
            case .addLineToPoint:
                let point = element.pointee.points[0]
                if let from = start {
                    let ends = [from, point].map { MKMapPoint(x: Double($0.x), y: Double($0.y)).coordinate }
                        .map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
                    if !CircleClip.outside(ends, circles: clipCircles).isEmpty { drawn = true }
                }
                start = point
            default:
                break
            }
        }
        return drawn
    }
}
#endif
