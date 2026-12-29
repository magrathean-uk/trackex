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
    /// A Day's lines prepared once (`DayRouteIndex`, #307): the pieces and chunk boxes come from it instead of being
    /// found again for every tile. Used only for a single track whose lines it matches; otherwise ignored.
    public var routeIndex: DayRouteIndex?

    public init(haloWidth: CGFloat? = nil, routeIndex: DayRouteIndex? = nil) {
        self.haloWidth = haloWidth
        self.routeIndex = routeIndex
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
            let prepared = tracks.count == 1 ? routeIndex.flatMap { $0.matches(track.lines) ? $0 : nil } : nil
            for (lineIndex, line) in track.lines.enumerated() where line.coordinates.count >= 2 {
                // An edge across the antimeridian is not drawn: projected straight it would cross the world.
                let path = CGMutablePath()
                let pieces = prepared?.pieces[lineIndex] ?? Self.seamPieces(line.coordinates).filter { $0.count >= 2 }.map {
                    DayRouteIndex.Piece(coordinates: $0, boxes: Self.chunkBoxes(of: $0))
                }
                for piece in pieces {
                    // Only the stretches whose box reaches the draw area are projected (#307).
                    for stretch in Self.visibleStretches(
                        of: piece.coordinates, boxes: piece.boxes, projection: projection, within: visible) {
                        path.addPath(Self.path(of: stretch.map(projection.point(for:)), within: visible, minimumStep: minimumStep))
                    }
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
                    stroke(item, width: haloWidth, alpha: TrackexRoute.haloLayerAlpha(core: item.alpha),
                           projection: projection, in: context)
                }
            }
        }
        context.setBlendMode(.normal)
        for item in strokes {
            stroke(item, width: style.lineWidth, alpha: item.alpha, projection: projection, in: context)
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
        _ item: Stroke, width: CGFloat, alpha: CGFloat, projection: some GlowProjection, in context: CGContext
    ) {
        guard !item.cutAt.isEmpty else {
            return stroke(item.path, width: width, colour: item.colour, alpha: alpha, in: context)
        }
        context.saveGState()
        defer { context.restoreGState() }
        Self.clipOut(item.cutAt, projection: projection, in: context)
        context.setLineCap(.butt)
        stroke(item.path, width: width, colour: item.colour, alpha: alpha, in: context)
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

    /// Vertices per chunk of a long line whose box is tested before it is projected.
    static let cullChunk = 256

    /// The parts of `piece` that can reach `rect`, tested before any vertex is projected (#307): a long piece is
    /// cut into chunks of `cullChunk` vertices, each sharing its last vertex with the next so no edge is lost; a chunk is
    /// kept when the box of its coordinates, projected from the box's corners (the projection is monotonic in each
    /// axis), meets `rect`, and neighbouring kept chunks form one stretch. A short piece is returned whole. The
    /// padding the caller put on `rect` (stroke and halo reach) keeps the joins and halos at the draw edge.
    static func visibleStretches(
        of piece: [Coordinate], projection: some GlowProjection, within rect: CGRect
    ) -> [ArraySlice<Coordinate>] {
        visibleStretches(of: piece, boxes: chunkBoxes(of: piece), projection: projection, within: rect)
    }

    /// The boxes of `piece`'s chunks, empty for a piece short enough to be drawn whole.
    static func chunkBoxes(of piece: [Coordinate]) -> [DayRouteIndex.ChunkBox] {
        guard piece.count > 2 * cullChunk else { return [] }
        var boxes: [DayRouteIndex.ChunkBox] = []
        var start = 0
        while start < piece.count - 1 {
            let end = min(start + cullChunk, piece.count - 1)
            var box = DayRouteIndex.ChunkBox(
                south: .infinity, north: -.infinity, west: .infinity, east: -.infinity, start: start, end: end)
            for i in start...end {
                box.south = min(box.south, piece[i].latitude)
                box.north = max(box.north, piece[i].latitude)
                box.west = min(box.west, piece[i].longitude)
                box.east = max(box.east, piece[i].longitude)
            }
            boxes.append(box)
            start = end
        }
        return boxes
    }

    /// `visibleStretches` from chunk boxes measured earlier (`chunkBoxes(of:)`, or a `DayRouteIndex`).
    static func visibleStretches(
        of piece: [Coordinate], boxes: [DayRouteIndex.ChunkBox], projection: some GlowProjection, within rect: CGRect
    ) -> [ArraySlice<Coordinate>] {
        guard !boxes.isEmpty else { return [piece[...]] }
        var stretches: [ArraySlice<Coordinate>] = []
        var open: Int?
        for chunk in boxes {
            let corners = [(chunk.south, chunk.west), (chunk.south, chunk.east), (chunk.north, chunk.west), (chunk.north, chunk.east)]
                .map { projection.point(for: Coordinate(latitude: $0.0, longitude: $0.1)) }
            let box = CGRect(
                x: corners.map(\.x).min() ?? 0, y: corners.map(\.y).min() ?? 0,
                width: (corners.map(\.x).max() ?? 0) - (corners.map(\.x).min() ?? 0),
                height: (corners.map(\.y).max() ?? 0) - (corners.map(\.y).min() ?? 0))
            if box.maxX >= rect.minX, box.minX <= rect.maxX, box.maxY >= rect.minY, box.minY <= rect.maxY {
                open = open ?? chunk.start
            } else if let from = open {
                stretches.append(piece[from...chunk.start])
                open = nil
            }
        }
        if let from = open { stretches.append(piece[from...]) }
        return stretches
    }

    /// `coordinates` cut wherever two neighbours lie more than half the world apart in longitude.
    static func seamPieces(_ coordinates: [Coordinate]) -> [[Coordinate]] {
        var pieces: [[Coordinate]] = []
        var current: [Coordinate] = []
        for c in coordinates {
            if let last = current.last, crossesSeam(last, c) {
                pieces.append(current)
                current = []
            }
            current.append(c)
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// Whether the edge between two neighbours crosses the antimeridian, so it is not drawn.
    static func crossesSeam(_ a: Coordinate, _ b: Coordinate) -> Bool { abs(b.longitude - a.longitude) > 180 }

    /// The colour of a line: its mean speed's band (`TrackexRoute.band(for:)`), or the amber glow colour when its
    /// speed is unknown.
    static func colour(for line: TrackLine) -> CGColor {
        TrackexRoute.speedColour(line.meanSpeed)
    }
}
