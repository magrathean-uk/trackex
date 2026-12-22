import Foundation

/// A circle on a plane (map points, tile pixels or metres): the part of a segment outside every one is what a
/// clip leaves drawn. One routine for the renderer's framing, the return control and the hit tests (#296).
struct SegmentMask {
    var x: Double
    var y: Double
    var radius: Double

    /// The parameter ranges of the segment `a`-`b` outside every mask.
    static func outside(
        from a: (x: Double, y: Double), to b: (x: Double, y: Double), masks: [SegmentMask]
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

    /// Distance from `point` to the part of the segment `a`-`b` outside every mask; infinity when none is.
    static func distance(
        from point: (x: Double, y: Double), toSegment a: (x: Double, y: Double), _ b: (x: Double, y: Double),
        masks: [SegmentMask]
    ) -> Double {
        var nearest = Double.infinity
        for (start, end) in outside(from: a, to: b, masks: masks) {
            let from = (x: a.x + (b.x - a.x) * start, y: a.y + (b.y - a.y) * start)
            let to = (x: a.x + (b.x - a.x) * end, y: a.y + (b.y - a.y) * end)
            nearest = min(nearest, distance(from: point, to: from, to))
        }
        return nearest
    }

    static func distance(
        from p: (x: Double, y: Double), to a: (x: Double, y: Double), _ b: (x: Double, y: Double)
    ) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared > 0 ? min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared)) : 0
        let x = a.x + t * dx - p.x, y = a.y + t * dy - p.y
        return (x * x + y * y).squareRoot()
    }
}
