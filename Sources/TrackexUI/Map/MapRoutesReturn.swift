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
    /// `routeBounds` can be long work, so it is asked for only when no route is known to be in view.
    public static func shows(visible: MKMapRect, routeBounds: @autoclosure () -> MKMapRect, drawnInView: Bool?) -> Bool {
        guard drawnInView != true else { return false }
        let bounds = routeBounds()
        guard !bounds.isNull, !visible.isNull, visible.width > 0 else { return false }
        if !visible.intersects(bounds) { return true }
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
        model.drawsFromTiles && model.rulesConfirmed ? tileModeBounds(model) : currentContent.visibleBounds
    }

    /// Whether any route is drawn in `rect` at `zoomScale`: true when a line the phone strokes or a segment of a
    /// tile under it is there, false when every tile under it is in memory and none of its segments is drawn in
    /// `rect` (outside it, under a zone, or left out as a copy of a line the phone strokes; APP-12) and no line reaches
    /// it, nil when that is not known (a tile not loaded yet, or too many tiles to look at).
    public func routesDrawn(in rect: MKMapRect, zoomScale: MKZoomScale, model: MapModel) -> Bool? {
        // A line counts by its segments meeting `rect`, not by its bounding box (APP-12).
        let lines = currentContent.tracks(intersecting: rect).flatMap(\.lines)
        let masks = DayRouteFraming.masks(for: currentContent.clipCircles)
        if lines.contains(where: { Self.reaches($0, rect, masks: masks) }) { return true }
        guard model.drawsFromTiles, model.rulesConfirmed, let tiles = model.routeTiles else { return false }
        let keys = RouteTileGeometry.keys(in: rect, zoom: RouteTileGeometry.dataZoom(for: zoomScale))
        guard !keys.isEmpty else { return nil }
        let clipCircles = model.clipCircles
        let cache: (RouteTileKey) -> RouteTile? = { tiles.cachedTile($0) }
        // What the renderer draws, stand-in ancestors included, each only inside the tiles it stands in for.
        for item in RouteTileHitTest.plan(keys, from: cache) where item.tile.segmentCount > 0 {
            let areas = item.clips.map { $0.map { RouteTileGeometry.mapRect($0).intersection(rect) } } ?? [rect]
            for area in areas where !area.isNull && !area.isEmpty {
                if Self.drawsSegment(of: item.tile, in: area, clipCircles: clipCircles, hiding: hiddenDays) { return true }
            }
        }
        return keys.allSatisfy { cache($0) != nil } ? false : nil
    }

    /// Whether a segment of `tile` reaching `rect` keeps a part outside every clip circle, as the renderer draws it,
    /// without those it leaves out for the days in `hiding` (`RouteTileHitTest.drawnVisits`).
    /// Asked in the tile's own pixels, segment by segment with no path built, and stops at the first drawn part, so
    /// a tile arriving costs a scan that ends early rather than a path of every segment in view (#301).
    static func drawsSegment(
        of tile: RouteTile, in rect: MKMapRect, clipCircles: [ZoneCircle], hiding: Set<LocalDay> = []
    ) -> Bool {
        guard tile.segmentCount > 0 else { return false }
        let span = RouteTileGeometry.tileSpan(zoom: tile.key.z)
        let perPixel = span / RouteTileGeometry.tilePixels
        let tileX = Double(tile.key.x) * span, tileY = Double(tile.key.y) * span
        let area = MKMapRect(
            x: (rect.minX - tileX) / perPixel, y: (rect.minY - tileY) / perPixel,
            width: rect.width / perPixel, height: rect.height / perPixel)
        for index in 0..<tile.segmentCount {
            let s = tile.segment(index)
            let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
            if max(x1, x2) < area.minX || min(x1, x2) > area.maxX || max(y1, y2) < area.minY || min(y1, y2) > area.maxY { continue }
            guard RouteTileHitTest.drawnVisits(of: tile, index, hiding: hiding) != nil else { continue }
            // The part of the segment inside `rect`, not its bounding box (APP-12).
            guard let (a, b) = Self.clip(CGPoint(x: x1, y: y1), CGPoint(x: x2, y: y2), to: area) else { continue }
            if clipCircles.isEmpty { return true }
            let ends = [a, b].map { MKMapPoint(x: tileX + Double($0.x) * perPixel, y: tileY + Double($0.y) * perPixel).coordinate }
                .map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
            if !CircleClip.outside(ends, circles: clipCircles).isEmpty { return true }
        }
        return false
    }

    /// Whether a visible segment of `line` meets `rect`: the parts outside every clip circle, as drawn, and no
    /// edge across the antimeridian (a lone point counts when it lies in `rect` and outside the masks).
    static func reaches(_ line: TrackLine, _ rect: MKMapRect, masks: [SegmentMask] = []) -> Bool {
        if line.coordinates.count == 1, let only = line.coordinates.first {
            let p = MKMapPoint(CLLocationCoordinate2D(latitude: only.latitude, longitude: only.longitude))
            return rect.contains(p) && !masks.contains { hypot(p.x - $0.x, p.y - $0.y) < $0.radius }
        }
        var reached = false
        DayRouteFraming.forEachVisibleSegment(of: line, masks: masks) { a, b in
            if clip(CGPoint(x: a.x, y: a.y), CGPoint(x: b.x, y: b.y), to: rect) != nil { reached = true }
            return reached
        }
        return reached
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
