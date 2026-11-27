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
        let projection = MapPointProjection(origin: MKMapRect.world.origin)
        let width = Double(MKMapSize.world.width)
        let masks = clipCircles.flatMap { circle -> [Mask] in
            let centre = projection.point(for: circle.centre)
            let radius = circle.radiusMetres * Double(projection.unitsPerMetre(across: circle))
            return [0, -width, width].map { Mask(x: Double(centre.x) + $0, y: Double(centre.y), radius: radius) }
        }
        var bounds = MKMapRect.null
        func add(_ x: Double, _ y: Double) { bounds = bounds.union(MKMapRect(x: x, y: y, width: 0, height: 0)) }
        for line in lines where line.coordinates.count >= 2 {
            for piece in GlowRenderCore.seamPieces(line.coordinates) where piece.count >= 2 {
                let points = piece.map { projection.point(for: $0) }.map { (x: Double($0.x), y: Double($0.y)) }
                for (a, b) in zip(points, points.dropFirst()) {
                    for (start, end) in outside(from: a, to: b, masks: masks) {
                        add(a.x + (b.x - a.x) * start, a.y + (b.y - a.y) * start)
                        add(a.x + (b.x - a.x) * end, a.y + (b.y - a.y) * end)
                    }
                }
            }
        }
        return bounds
    }

    /// A drawn clip circle in map points.
    struct Mask {
        var x: Double
        var y: Double
        var radius: Double
    }

    /// The parameter ranges of the segment `a`-`b` outside every mask.
    static func outside(
        from a: (x: Double, y: Double), to b: (x: Double, y: Double), masks: [Mask]
    ) -> [(Double, Double)] {
        let dx = b.x - a.x, dy = b.y - a.y
        let length2 = dx * dx + dy * dy
        var inside: [(Double, Double)] = []
        for mask in masks {
            let px = a.x - mask.x, py = a.y - mask.y
            let c = px * px + py * py - mask.radius * mask.radius
            guard length2 > 0 else {
                if c < 0 { inside.append((0, 1)) }
                continue
            }
            let half = (px * dx + py * dy) / length2
            let disc = half * half - c / length2
            guard disc > 0 else { continue }
            let root = disc.squareRoot()
            let enter = max(0, -half - root), leave = min(1, -half + root)
            if enter < leave { inside.append((enter, leave)) }
        }
        var visible: [(Double, Double)] = []
        var from = 0.0
        for (enter, leave) in inside.sorted(by: { $0.0 < $1.0 }) {
            if enter > from { visible.append((from, enter)) }
            from = max(from, leave)
        }
        if from < 1 || (length2 == 0 && inside.isEmpty) { visible.append((from, 1)) }
        return visible
    }
}
#endif
