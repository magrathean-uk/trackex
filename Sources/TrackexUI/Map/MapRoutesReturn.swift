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
        // A line counts by its segments meeting `rect`, not by its bounding box (APP-12).
        let lines = currentContent.tracks(intersecting: rect).flatMap(\.lines)
        if lines.contains(where: { Self.reaches($0, rect) }) { return true }
        guard model.drawsFromTiles, let tiles = model.routeTiles else { return false }
        let keys = RouteTileGeometry.keys(in: rect, zoom: RouteTileGeometry.dataZoom(for: zoomScale))
        guard !keys.isEmpty else { return nil }
        let clipCircles = model.clipCircles
        let cache: (RouteTileKey) -> RouteTile? = { tiles.cachedTile($0) }
        // What the renderer draws, stand-in ancestors included, each only inside the tiles it stands in for.
        for item in RouteTileHitTest.plan(keys, from: cache) where item.tile.segmentCount > 0 {
            let areas = item.clips.map { $0.map { RouteTileGeometry.mapRect($0).intersection(rect) } } ?? [rect]
            for area in areas where !area.isNull && !area.isEmpty {
                if Self.drawsSegment(of: item.tile, in: area, clipCircles: clipCircles) { return true }
            }
        }
        return keys.allSatisfy { cache($0) != nil } ? false : nil
    }

    /// Whether a segment of `tile` reaching `rect` keeps a part outside every clip circle, as the renderer draws it.
    static func drawsSegment(of tile: RouteTile, in rect: MKMapRect, clipCircles: [ZoneCircle]) -> Bool {
        let path = RouteTileGeometry.path(of: tile, within: rect, padding: 0, origin: MKMapPoint(x: 0, y: 0))
        guard !path.isEmpty else { return false }
        var drawn = false
        var start: CGPoint?
        path.applyWithBlock { element in
            guard !drawn else { return }
            switch element.pointee.type {
            case .moveToPoint:
                start = element.pointee.points[0]
            case .addLineToPoint:
                let point = element.pointee.points[0]
                // The part of the segment inside `rect`, not its bounding box (APP-12).
                if let from = start, let (a, b) = Self.clip(from, point, to: rect) {
                    let ends = [a, b].map { MKMapPoint(x: Double($0.x), y: Double($0.y)).coordinate }
                        .map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
                    if clipCircles.isEmpty || !CircleClip.outside(ends, circles: clipCircles).isEmpty { drawn = true }
                }
                start = point
            default:
                break
            }
        }
        return drawn
    }

    /// Whether a segment of `line` meets `rect` (a lone point counts when it lies in it).
    static func reaches(_ line: TrackLine, _ rect: MKMapRect) -> Bool {
        let points = line.coordinates.map {
            let p = MKMapPoint(CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude))
            return CGPoint(x: p.x, y: p.y)
        }
        guard let first = points.first else { return false }
        if points.count == 1 { return rect.contains(MKMapPoint(x: Double(first.x), y: Double(first.y))) }
        return zip(points, points.dropFirst()).contains { clip($0, $1, to: rect) != nil }
    }

    /// The part of the segment from `a` to `b` inside `rect` (Liang-Barsky), or nil when it misses.
    static func clip(_ a: CGPoint, _ b: CGPoint, to rect: MKMapRect) -> (CGPoint, CGPoint)? {
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
        var t0 = 0.0, t1 = 1.0
        for (p, q) in [(-dx, Double(a.x) - rect.minX), (dx, rect.maxX - Double(a.x)),
                       (-dy, Double(a.y) - rect.minY), (dy, rect.maxY - Double(a.y))] {
            if p == 0 {
                if q < 0 { return nil }
                continue
            }
            let t = q / p
            if p < 0 { t0 = max(t0, t) } else { t1 = min(t1, t) }
            if t0 > t1 { return nil }
        }
        func at(_ t: Double) -> CGPoint { CGPoint(x: Double(a.x) + t * dx, y: Double(a.y) + t * dy) }
        return (at(t0), at(t1))
    }
}
#endif
