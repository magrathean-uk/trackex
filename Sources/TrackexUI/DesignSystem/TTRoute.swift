import CoreGraphics
import Foundation

/// Route colour and glow tokens (docs/design/DESIGN.md, "Speed ramp"). The renderer needs
/// `CGColor`s on the macOS test host, so the ramp lives here as well as in the colour sets;
/// the renderer, the legend and the day route read only these.
public enum TTRoute {
    // MARK: Glow geometry

    /// Width of a line's core on the all-time map, in points.
    public static let allTimeLineWidth: CGFloat = 2.5
    /// Alpha of one visit on the all-time map; brightness adds up with visits.
    public static let allTimeBaseAlpha: CGFloat = 0.35
    /// Width of a line's core on the day route, in points.
    public static let dayLineWidth: CGFloat = 2.5
    /// Alpha of the day route.
    public static let dayBaseAlpha: CGFloat = 0.9
    /// The halo is this many times as wide as the core.
    public static let haloWidthFactor: CGFloat = 3
    /// The halo's alpha relative to the core's.
    public static let haloAlpha: CGFloat = 0.4
    /// The faintest a line's core is drawn, so a single visit in the slowest colour still reaches 3:1
    /// against the dark map with its halo (A11-14).
    public static let minimumCoreAlpha: CGFloat = 0.6

    /// A line's core alpha: `base` per visit, summed over its visits, never below `minimumCoreAlpha`, at most 1.
    public static func coreAlpha(base: CGFloat, visits: Int) -> CGFloat {
        min(1, max(minimumCoreAlpha, base * CGFloat(max(1, visits))))
    }

    // MARK: Colour

    /// The all-time glow colour (`routeGlow`, `#FF9E33`); also the fallback for an unknown speed.
    public static let glow = CGColor(srgbRed: 1.0, green: 0x9E / 255, blue: 0x33 / 255, alpha: 1)

    /// The base-map veil: `surfaceRaised` (`#131518`) at `TTOpacity.mapVeil`, composited over the muted
    /// cartography so each sRGB component lands halfway between the land colour and the surface.
    public static let mapVeil = CGColor(
        srgbRed: 0x13 / 255, green: 0x15 / 255, blue: 0x18 / 255, alpha: CGFloat(TTOpacity.mapVeil))

    /// The five speed stops, slow to fast, evenly spaced on the ramp (`speedRamp0` to `speedRamp4`).
    public static let speedStops: [CGColor] = [
        (0x7A, 0x45, 0xC8), (0xC0, 0x4B, 0xAF), (0xE2, 0x48, 0x6A), (0xFA, 0x8E, 0x3F), (0xFC, 0xE6, 0x8E)
    ].map { CGColor(srgbRed: Double($0.0) / 255, green: Double($0.1) / 255, blue: Double($0.2) / 255, alpha: 1) }

    /// The speed (m/s) at the top of the scale, about 130 km/h.
    public static let speedScaleTop: Double = 36

    /// Speeds (km/h) the legend labels.
    public static let legendTicksKmh: [Double] = [5, 20, 50, 100]
    /// The same ticks in a miles locale (mph).
    public static let legendTicksMph: [Double] = [5, 10, 30, 60]

    /// Position on the ramp, 0 to 1: the square root of speed over the scale top, clamped.
    public static func speedPosition(_ metresPerSecond: Double) -> Double {
        guard metresPerSecond.isFinite else { return 0 }
        return (min(1, max(0, metresPerSecond / speedScaleTop))).squareRoot()
    }

    /// The colour at `metresPerSecond`: the stops interpolated in sRGB along `speedPosition`.
    public static func speedColour(_ metresPerSecond: Double) -> CGColor {
        colour(atPosition: speedPosition(metresPerSecond))
    }

    /// The colour at a ramp position, 0 to 1.
    public static func colour(atPosition position: Double) -> CGColor {
        let scaled = min(1, max(0, position)) * Double(speedStops.count - 1)
        let lower = min(speedStops.count - 2, Int(scaled))
        let fraction = scaled - Double(lower)
        let a = speedStops[lower].components ?? [0, 0, 0, 1]
        let b = speedStops[lower + 1].components ?? [0, 0, 0, 1]
        func mix(_ i: Int) -> Double { Double(a[i]) + (Double(b[i]) - Double(a[i])) * fraction }
        return CGColor(srgbRed: mix(0), green: mix(1), blue: mix(2), alpha: 1)
    }
}
