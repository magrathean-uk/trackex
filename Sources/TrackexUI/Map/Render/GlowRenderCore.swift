import CoreGraphics
import Foundation
import TrackexCore

/// CoreGraphics glow drawing of track lines (the `GlowRendering` seam). Builds on macOS and iOS.
///
/// Every clip circle is cut out of the context before anything is drawn, so no pixel inside a zone
/// or deleted area is lit at any simplification level. Each line is stroked on its own path and
/// two lines are never joined. Halos pile up in their own layer under a ceiling; cores blend normally in band order,
/// so overlapping routes keep their hue and brightness grows with `visits` up to the band's colour.
///
/// A tile costs what it shows, not what the history holds (after Tesatlas's route tiles): only the
/// stretches of a line that reach the tile (its clip, widened by the halo) are added to the path,
/// and a vertex closer than two device pixels (under a point on the phone) to the last one kept is
/// skipped. Without this a zoomed-out tile stroked every vertex of every line under it, and with a
/// Health import's history a tile took seconds, so MapKit showed no routes at that zoom until it
/// was done. The skipping does not depend on the tile, so neighbouring tiles meet seamlessly.
public struct GlowRenderCore: GlowRendering {
    /// The halo's width in drawing units for every draw (0: no halo, the all-time overview tier of
    /// `TrackexRoute.allTimeStroke`); nil draws it `TrackexRoute.haloWidthFactor` times the core's width.
    public var haloWidth: CGFloat?

    public init(haloWidth: CGFloat? = nil) {
        self.haloWidth = haloWidth
    }

    /// Draws `tracks` with the glow. Blending (B4, M8): the halos pile up in a layer of their own laid on the
    /// map at `TrackexRoute.haloCeiling` (`haloLayer`), so a pile of halos never turns white; the cores are drawn
    /// over it with normal blending in `TrackexRoute.drawRank` order (unknown speed, then slow to fast, the faster
    /// band on top), so where routes overlap the top route keeps its hue and repeated lines of one band brighten
    /// only up to that band's colour.
    public func draw(
        _ tracks: [DayTrack],
        in context: CGContext,
        projection: some GlowProjection,
        clipCircles: [ZoneCircle],
        style: GlowStyle
    ) {
        let haloWidth = self.haloWidth ?? style.lineWidth * TrackexRoute.haloWidthFactor
        context.saveGState()
        defer { context.restoreGState() }

        let bounds = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        Self.clipOut(clipCircles, projection: projection, in: context)

        context.setLineCap(.round)
        context.setLineJoin(.round)

        let device = context.convertToUserSpace(CGSize(width: 1, height: 1))
        let minimumStep = Self.minimumStepPixels * min(abs(device.width), abs(device.height))
        let reach = max(haloWidth, style.lineWidth) / 2 + minimumStep
        let visible = bounds.insetBy(dx: -reach, dy: -reach)

        var strokes: [Stroke] = []
        for track in tracks {
            for line in track.lines where line.coordinates.count >= 2 {
                // An edge across the antimeridian is not drawn: projected straight it would cross the world.
                let path = CGMutablePath()
                for piece in Self.seamPieces(line.coordinates) where piece.count >= 2 {
                    path.addPath(Self.path(of: piece.map(projection.point(for:)), within: visible, minimumStep: minimumStep))
                }
                guard !path.isEmpty else { continue }
                let band = TrackexRoute.band(for: line.meanSpeed)
                strokes.append(Stroke(
                    path: path, colour: TrackexRoute.colour(of: band),
                    alpha: TrackexRoute.coreAlpha(base: style.baseAlpha, visits: line.visits),
                    rank: TrackexRoute.drawRank(band: band), order: strokes.count, cutAt: line.cutAt))
            }
        }
        guard !strokes.isEmpty else { return }
        strokes.sort(by: Stroke.drawsBefore)
        if haloWidth > 0 {
            Self.haloLayer(in: context) {
                for item in strokes {
                    stroke(item, width: haloWidth, colour: item.colour,
                           alpha: TrackexRoute.haloLayerAlpha(core: item.alpha), projection: projection, in: context)
                }
            }
        }
        context.setBlendMode(.normal)
        for item in strokes {
            stroke(item, width: style.lineWidth, colour: item.colour, alpha: item.alpha, projection: projection, in: context)
        }
    }

    /// One line's core as drawn: its path, colour, alpha and place in the draw order.
    private struct Stroke {
        var path: CGPath
        var colour: CGColor
        var alpha: CGFloat
        var rank: Int
        var order: Int
        /// Circles a clip cut the line at: it ends flat there and its stroke and halo stay out of them (APP-06).
        var cutAt: [ZoneCircle] = []

        static func drawsBefore(_ a: Stroke, _ b: Stroke) -> Bool {
            if a.rank != b.rank { return a.rank < b.rank }
            if a.alpha != b.alpha { return a.alpha < b.alpha }
            return a.order < b.order
        }
    }

    /// Runs `body` (halo strokes) in a transparency layer laid on the context at `TrackexRoute.haloCeiling`: the
    /// glow and the route tiles both use it. Inside it the halos pile up source-over in band order, so a stack
    /// of one band's halos saturates to that band's colour, never to white (the additive sum did: the sample
    /// city's stacked commute wore a grey fringe), and the layer's alpha is the most any pile adds to the map.
    public static func haloLayer(in context: CGContext, _ body: () -> Void) {
        context.saveGState()
        context.setBlendMode(.normal)
        context.setAlpha(TrackexRoute.haloCeiling)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setAlpha(1)
        context.setBlendMode(.normal)
        body()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// Cuts every circle out of the context's clip, so nothing drawn after it lights a pixel inside a
    /// zone or deleted area. The glow lines and the hub route tiles both draw through this.
    public static func clipOut(_ clipCircles: [ZoneCircle], projection: some GlowProjection, in context: CGContext) {
        // One clip per circle: the intersection of the outsides is the outside of the union.
        let bounds = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        let shifts: [CGFloat] = projection.wrapWidth.map { [0, -$0, $0] } ?? [0]
        for circle in clipCircles {
            let radius = circle.radiusMetres * Double(projection.unitsPerMetre(across: circle))
            guard radius.isFinite, radius > 0 else { continue }
            let projected = projection.point(for: circle.centre)
            guard projected.x.isFinite, projected.y.isFinite else { continue }
            // A circle near the antimeridian is cut where the world repeats as well (round 2 review).
            for shift in shifts {
                let ellipse = CGRect(
                    x: projected.x + shift - radius, y: projected.y - radius, width: radius * 2, height: radius * 2)
                guard shift == 0 || ellipse.intersects(bounds) else { continue }
                let path = CGMutablePath()
                path.addRect(bounds)
                path.addEllipse(in: ellipse)
                context.addPath(path)
                context.clip(using: .evenOdd)
            }
        }
    }

    /// A line cut by a clip (APP-06) is stroked with a butt cap and with its cut circles taken out of the clip, so
    /// neither its end nor its halo lights a pixel inside a deleted area the live clip circles no longer hold.
    private func stroke(
        _ item: Stroke, width: CGFloat, colour: CGColor, alpha: CGFloat, projection: some GlowProjection,
        in context: CGContext
    ) {
        guard !item.cutAt.isEmpty else {
            return stroke(item.path, width: width, colour: colour, alpha: alpha, in: context)
        }
        context.saveGState()
        defer { context.restoreGState() }
        Self.clipOut(item.cutAt, projection: projection, in: context)
        context.setLineCap(.butt)
        stroke(item.path, width: width, colour: colour, alpha: alpha, in: context)
    }

    private func stroke(_ path: CGPath, width: CGFloat, colour: CGColor, alpha: CGFloat, in context: CGContext) {
        context.setLineWidth(width)
        context.setStrokeColor(colour.copy(alpha: alpha) ?? colour)
        context.addPath(path)
        context.strokePath()
        MapPerf.noteStroke()
    }

    /// Vertices closer than this many device pixels to the last vertex kept are skipped.
    static let minimumStepPixels: CGFloat = 2

    /// The drawn part of a polyline: the stretches whose segments reach `rect`, each a subpath, with
    /// every vertex closer than `minimumStep` to the previous kept vertex skipped (the last vertex is
    /// always kept, so a line ends where it ends). A segment that crosses `rect` without a vertex in
    /// it is kept.
    static func path(of points: [CGPoint], within rect: CGRect, minimumStep: CGFloat) -> CGMutablePath {
        let path = CGMutablePath()
        guard var previous = points.first, points.count >= 2 else { return path }
        let stepSquared = minimumStep * minimumStep
        var drawing = false
        for (index, point) in points.enumerated().dropFirst() {
            let dx = point.x - previous.x, dy = point.y - previous.y
            if dx * dx + dy * dy < stepSquared, index < points.count - 1 { continue }
            let reaches = max(previous.x, point.x) >= rect.minX && min(previous.x, point.x) <= rect.maxX
                && max(previous.y, point.y) >= rect.minY && min(previous.y, point.y) <= rect.maxY
            if reaches {
                if !drawing { path.move(to: previous) }
                path.addLine(to: point)
                drawing = true
            } else {
                drawing = false
            }
            previous = point
        }
        return path
    }

    /// `coordinates` cut wherever two neighbours lie more than half the world apart in longitude.
    static func seamPieces(_ coordinates: [Coordinate]) -> [[Coordinate]] {
        var pieces: [[Coordinate]] = []
        var current: [Coordinate] = []
        for c in coordinates {
            if let last = current.last, abs(c.longitude - last.longitude) > 180 {
                pieces.append(current)
                current = []
            }
            current.append(c)
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// The colour of a line: its mean speed's band (`TrackexRoute.band(for:)`), or the amber glow colour when its
    /// speed is unknown.
    static func colour(for line: TrackLine) -> CGColor {
        TrackexRoute.speedColour(line.meanSpeed)
    }
}
