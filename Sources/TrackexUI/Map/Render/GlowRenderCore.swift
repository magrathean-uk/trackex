import CoreGraphics
import Foundation
import TrackexCore

/// CoreGraphics glow drawing of track lines (the `GlowRendering` seam). Builds on macOS and iOS.
///
/// Every clip circle is cut out of the context before anything is drawn, so no pixel inside a zone
/// or deleted area is lit at any simplification level. Each line is stroked on its own path and
/// two lines are never joined. Lines blend additively, so brightness grows with `visits` and with
/// overlapping routes.
public struct GlowRenderCore: GlowRendering {
    /// Speeds (m/s) at both ends of the fixed colour scale: slow is blue, fast is red.
    public static let speedScale: ClosedRange<Double> = 0...35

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

        // One clip per circle: the intersection of the outsides is the outside of the union.
        let bounds = context.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        for circle in clipCircles {
            let radius = circle.radiusMetres * Double(projection.unitsPerMetre(at: circle.centre))
            guard radius.isFinite, radius > 0 else { continue }
            let centre = projection.point(for: circle.centre)
            guard centre.x.isFinite, centre.y.isFinite else { continue }
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addEllipse(in: CGRect(
                x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
            context.addPath(path)
            context.clip(using: .evenOdd)
        }

        context.setBlendMode(.plusLighter)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for track in tracks {
            for line in track.lines where line.coordinates.count >= 2 {
                let colour = Self.colour(for: line, style: style)
                let path = CGMutablePath()
                for (index, coordinate) in line.coordinates.enumerated() {
                    let point = projection.point(for: coordinate)
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                let alpha = min(1, max(0, style.baseAlpha * CGFloat(max(1, line.visits))))
                // A wide faint halo under a narrow core gives the glow.
                stroke(path, width: style.lineWidth * 3, colour: colour, alpha: alpha * 0.25, in: context)
                stroke(path, width: style.lineWidth, colour: colour, alpha: alpha, in: context)
            }
        }
    }

    private func stroke(_ path: CGPath, width: CGFloat, colour: CGColor, alpha: CGFloat, in context: CGContext) {
        context.setLineWidth(width)
        context.setStrokeColor(colour.copy(alpha: alpha) ?? colour)
        context.addPath(path)
        context.strokePath()
    }

    /// The colour of a line: the single glow colour, or the speed scale when asked and known.
    static func colour(for line: TrackLine, style: GlowStyle) -> CGColor {
        guard style.colourBySpeed, let speed = line.meanSpeed, speed >= 0 else { return glowColour }
        return speedColour(speed)
    }

    static let glowColour = CGColor(srgbRed: 1.0, green: 0.62, blue: 0.2, alpha: 1)

    /// Blue at the slow end of `speedScale` through green and yellow to red at the fast end.
    static func speedColour(_ speed: Double) -> CGColor {
        let range = speedScale
        let t = min(1, max(0, (speed - range.lowerBound) / (range.upperBound - range.lowerBound)))
        let hue = (1 - t) * (2.0 / 3.0)  // 0.667 blue down to 0 red
        let sector = hue * 6
        let x = 1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1)
        let rgb: [Double]
        switch Int(sector) {
        case 0: rgb = [1, x, 0]
        case 1: rgb = [x, 1, 0]
        case 2: rgb = [0, 1, x]
        case 3: rgb = [0, x, 1]
        default: rgb = [0, 0, 1]
        }
        return CGColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
    }
}
