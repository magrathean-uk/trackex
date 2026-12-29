#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

extension MapOverlayDriver {
    /// The box of the visible tile segments and all it depends on.
    struct TileBounds {
        var box: MKMapRect
        var clipCircles: [ZoneCircle]
        var tiles: [RouteTile]
        var visible: MKMapRect?
    }

    /// `visibleTileBounds` walked again only when the box, the circles or a covering tile changed; nothing is kept
    /// while a covering tile is missing.
    func visibleTileBounds(in box: MKMapRect, clipCircles: [ZoneCircle], tiles: any RouteTileProviding) -> MKMapRect? {
        let wanted = RouteTileGeometry.coveringKeys(in: box, zoom: 10)
        let covering = wanted.compactMap { tiles.cachedTile($0) }
        guard !wanted.isEmpty, covering.count == wanted.count else {
            tileBounds = nil
            return nil
        }
        if let known = tileBounds, MKMapRectEqualToRect(known.box, box), known.clipCircles == clipCircles, known.tiles == covering {
            return known.visible
        }
        let visible = Self.visibleTileBounds(in: box, clipCircles: clipCircles, tiles: { tiles.cachedTile($0) })
        tileBounds = TileBounds(box: box, clipCircles: clipCircles, tiles: covering, visible: visible)
        return visible
    }

    /// Whether a clip circle reaches into `box` (its centre's nearest point is inside the radius), in map points.
    static func zoneReaches(_ box: MKMapRect, masks: [SegmentMask]) -> Bool {
        masks.contains { mask in
            let nearestX = min(max(mask.x, box.minX), box.maxX), nearestY = min(max(mask.y, box.minY), box.maxY)
            return hypot(mask.x - nearestX, mask.y - nearestY) < mask.radius
        }
    }

    /// The box around the visible parts of the tile segments in memory under `box`, or nil when they are not all
    /// there: a summary box that a zone only partly covers would frame the hidden part too, and the drawn segments
    /// are what the camera should frame (#296). Only segments outside every clip circle count, cut where they enter
    /// one; a stand-in ancestor counts inside its footprint only. Nil also when the tiles hold more than `segmentLimit`
    /// segments: a box from some of them would leave drawn routes out of the frame, so the caller takes the summary's.
    static func visibleTileBounds(
        in box: MKMapRect, clipCircles: [ZoneCircle], tiles cache: (RouteTileKey) -> RouteTile?,
        segmentLimit: Int = 400_000
    ) -> MKMapRect? {
        let wanted = RouteTileGeometry.coveringKeys(in: box, zoom: 10)
        guard !wanted.isEmpty, wanted.allSatisfy({ cache($0) != nil }) else { return nil }
        let masks = DayRouteFraming.masks(for: clipCircles)
        let plan = RouteTileHitTest.plan(wanted, from: cache)
        guard plan.reduce(0, { $0 + $1.tile.segmentCount }) <= segmentLimit else { return nil }
        var bounds = MKMapRect.null
        for item in plan where item.tile.segmentCount > 0 {
            let tile = item.tile
            let span = RouteTileGeometry.tileSpan(zoom: tile.key.z)
            let perPixel = span / RouteTileGeometry.tilePixels
            let tileX = Double(tile.key.x) * span, tileY = Double(tile.key.y) * span
            let areas = item.clips?.map(RouteTileGeometry.mapRect)
            for index in 0..<tile.segmentCount {
                let s = tile.segment(index)
                let a = (x: tileX + Double(s.x1) * perPixel, y: tileY + Double(s.y1) * perPixel)
                let b = (x: tileX + Double(s.x2) * perPixel, y: tileY + Double(s.y2) * perPixel)
                if let areas {
                    let reach = MKMapRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                    guard areas.contains(where: { $0.intersects(reach) || $0.contains(MKMapPoint(x: a.x, y: a.y)) }) else { continue }
                }
                for (start, end) in SegmentMask.outside(from: a, to: b, masks: masks) {
                    for t in [start, end] {
                        bounds = bounds.union(MKMapRect(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t, width: 0, height: 0))
                    }
                }
            }
        }
        return bounds.isNull ? nil : bounds
    }
}
#endif
