import CoreGraphics
import Foundation
import TrackexCore

/// CoreGraphics glow drawing of track lines (the `GlowRendering` seam). Builds on macOS and iOS.
///
/// Every clip circle is cut out of the context before anything is drawn, so no pixel inside a zone
/// or deleted area is lit at any simplification level. Each line is stroked on its own path and
/// two lines are never joined. Lines blend additively, so brightness grows with `visits` and with
/// overlapping routes.
///
/// A tile costs what it shows, not what the history holds (after Tesatlas's route tiles): only the
/// stretches of a line that reach the tile (its clip, widened by the halo) are added to the path,
/// and a vertex closer than two device pixels (under a point on the phone) to the last one kept is
/// skipped. Without this a zoomed-out tile stroked every vertex of every line under it, and with a
/// Health import's history a tile took seconds, so MapKit showed no routes at that zoom until it
/// was done. The skipping does not depend on the tile, so neighbouring tiles meet seamlessly.
public struct GlowRenderCore: GlowRendering {
    public init() {}

    public func draw(
        _ tracks: [DayTrack],
        in context: CGContext,
        projection: some GlowProjection,
        clipCircles: [ZoneCircle],
        style: GlowStyle
    ) {
        context.saveGState()
        defer { context.restoreGState() }

        let bounds = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        Self.clipOut(clipCircles, projection: projection, in: context)

        context.setBlendMode(.plusLighter)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        let device = context.convertToUserSpace(CGSize(width: 1, height: 1))
        let minimumStep = Self.minimumStepPixels * min(abs(device.width), abs(device.height))
        let haloReach = style.lineWidth * TrackexRoute.haloWidthFactor / 2 + minimumStep
        let visible = bounds.insetBy(dx: -haloReach, dy: -haloReach)

        for track in tracks {
            for line in track.lines where line.coordinates.count >= 2 {
                // An edge across the antimeridian is not drawn: projected straight it would cross the world.
                let path = CGMutablePath()
                for piece in Self.seamPieces(line.coordinates) where piece.count >= 2 {
                    path.addPath(Self.path(of: piece.map(projection.point(for:)), within: visible, minimumStep: minimumStep))
                }
                guard !path.isEmpty else { continue }
                let colour = Self.colour(for: line)
                let alpha = TrackexRoute.coreAlpha(base: style.baseAlpha, visits: line.visits)
                // A wide faint halo under a narrow core gives the glow.
                stroke(
                    path, width: style.lineWidth * TrackexRoute.haloWidthFactor, colour: colour,
                    alpha: alpha * TrackexRoute.haloAlpha, in: context)
                stroke(path, width: style.lineWidth, colour: colour, alpha: alpha, in: context)
            }
        }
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

    private func stroke(_ path: CGPath, width: CGFloat, colour: CGColor, alpha: CGFloat, in context: CGContext) {
        context.setLineWidth(width)
        context.setStrokeColor(colour.copy(alpha: alpha) ?? colour)
        context.addPath(path)
        context.strokePath()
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
