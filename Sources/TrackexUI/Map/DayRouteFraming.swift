#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

/// What the Day camera may frame: only route that is drawn (#172). A zone or deleted area hides the route
/// inside it, so the hidden part must not pull the camera towards the place it hides.
public enum DayRouteFraming {
    /// Map-point bounds of what the renderer draws of `lines`, or `MKMapRect.null` when nothing is drawn. It works
    /// on the renderer's own geometry (round 3 medium 5): the same seam pieces (no edge across the antimeridian) and
    /// the same projected masks, each world copy included; every edge is cut where it enters or leaves a mask, and
    /// the cut points count, so a visible stretch that starts under a mask is framed from its start.
    public static func visibleBounds(of lines: [TrackLine], clipCircles: [ZoneCircle]) -> MKMapRect {
        // Never cancelled, so always answered.
        visibleBounds(of: lines, clipCircles: clipCircles, cancelled: { false }) ?? .null
    }

    /// The same for work off the main actor: nil as soon as `cancelled` says so, checked at every line and every
    /// `GlowOverlayContent.cancellationStride` visible segments (APP-10).
    static func visibleBounds(
        of lines: [TrackLine], clipCircles: [ZoneCircle], cancelled: () -> Bool
    ) -> MKMapRect? {
        let masks = masks(for: clipCircles)
        var bounds = MKMapRect.null
        var segments = 0
        var stopped = false
        for line in lines {
            if cancelled() { return nil }
            forEachVisibleSegment(of: line, masks: masks) { from, to in
                bounds = bounds.union(MKMapRect(x: from.x, y: from.y, width: 0, height: 0))
                    .union(MKMapRect(x: to.x, y: to.y, width: 0, height: 0))
                segments += 1
                stopped = segments % GlowOverlayContent.cancellationStride == 0 && cancelled()
                return stopped
            }
            if stopped { return nil }
        }
        return bounds
    }

    typealias Mask = SegmentMask

    /// The parameter ranges of the segment `a`-`b` outside every mask.
    static func outside(
        from a: (x: Double, y: Double), to b: (x: Double, y: Double), masks: [Mask]
    ) -> [(Double, Double)] {
        SegmentMask.outside(from: a, to: b, masks: masks)
    }

    /// The clip circles as drawn in map points: each in the world copy it sits in and the copies either side.
    static func masks(for clipCircles: [ZoneCircle]) -> [Mask] {
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let width = Double(MKMapSize.world.width)
        return clipCircles.flatMap { circle -> [Mask] in
            let centre = projection.point(for: circle.centre)
            let radius = circle.radiusMetres * Double(projection.unitsPerMetre(across: circle))
            return [0, -width, width].map { Mask(x: Double(centre.x) + $0, y: Double(centre.y), radius: radius) }
        }
    }

    /// The visible parts of `line`, as the renderer draws it (seam pieces, every edge cut at the masks), each as
    /// a pair of map points. `body` returns true to stop early. Used by framing, the return control and hit tests
    /// so they all see the same ink (#296).
    static func forEachVisibleSegment(
        of line: TrackLine, masks: [Mask], _ body: ((x: Double, y: Double), (x: Double, y: Double)) -> Bool
    ) {
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        guard line.coordinates.count >= 2 else { return }
        for piece in GlowRenderCore.seamPieces(line.coordinates) where piece.count >= 2 {
            let points = piece.map { projection.point(for: $0) }.map { (x: Double($0.x), y: Double($0.y)) }
            for (a, b) in zip(points, points.dropFirst()) {
                for (start, end) in outside(from: a, to: b, masks: masks) {
                    let from = (x: a.x + (b.x - a.x) * start, y: a.y + (b.y - a.y) * start)
                    let to = (x: a.x + (b.x - a.x) * end, y: a.y + (b.y - a.y) * end)
                    if body(from, to) { return }
                }
            }
        }
    }
}
#endif
