import CoreGraphics
import Foundation

/// Route colour and glow tokens (docs/design/DESIGN.md, "Speed bands"). The renderer needs
/// `CGColor`s on the macOS test host, so the bands live here as well as in the colour sets;
/// the renderer, the legend and the day route read only these.
public enum TrackexRoute {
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

    /// The base-map veil: `surfaceRaised` (`#131518`) at `TrackexOpacity.mapVeil`, composited over the muted
    /// cartography so each sRGB component lands halfway between the land colour and the surface.
    public static let mapVeil = CGColor(
        srgbRed: 0x13 / 255, green: 0x15 / 255, blue: 0x18 / 255, alpha: CGFloat(TrackexOpacity.mapVeil))

    /// The five speed band colours, slow to fast, indexed by `SpeedBand.rawValue` (`speedRamp0` to
    /// `speedRamp4`, docs/design/DESIGN.md "Speed bands"). Distinct hues, none amber, rising in luminance.
    public static let speedStops: [CGColor] = [
        (0x92, 0xA2, 0xFF), (0xF2, 0x9B, 0xBF), (0x45, 0xD5, 0x93), (0xAE, 0xDE, 0xFF), (0xD8, 0xF4, 0x7B)
    ].map { CGColor(srgbRed: Double($0.0) / 255, green: Double($0.1) / 255, blue: Double($0.2) / 255, alpha: 1) }

    /// The band edges in km/h, walk to run, run to cycle, cycle to drive and drive to fast.
    public static let bandEdgesKmh: [Double] = [7, 15, 35, 90]
    /// The same edges in m/s, the unit every speed is classified in.
    public static let bandEdges: [Double] = bandEdgesKmh.map { $0 / 3.6 }

    /// The band of a speed in m/s, classified unrounded; an edge belongs to the faster band. Missing,
    /// negative or non-finite speed has no band and draws in `glow`.
    public static func band(for metresPerSecond: Double?) -> SpeedBand? {
        guard let speed = metresPerSecond, speed.isFinite, speed >= 0 else { return nil }
        return SpeedBand(rawValue: bandEdges.lastIndex { speed >= $0 }.map { $0 + 1 } ?? 0)
    }

    /// The colour of a band, or `glow` without one.
    public static func colour(of band: SpeedBand?) -> CGColor {
        band.map { speedStops[$0.rawValue] } ?? glow
    }

    /// The colour a line of this mean speed draws in: its band's colour, or `glow` when the speed is unknown.
    public static func speedColour(_ metresPerSecond: Double?) -> CGColor {
        colour(of: band(for: metresPerSecond))
    }
}

/// The five typical-speed bands of the route colours (docs/design/DESIGN.md "Speed bands"). The words
/// describe typical speeds only: speed alone cannot tell what the owner was doing.
public enum SpeedBand: Int, CaseIterable, Sendable {
    case walk, run, cycle, drive, fast

    /// The band's word in the key.
    public var name: String {
        switch self {
        case .walk: "Walk"
        case .run: "Run"
        case .cycle: "Cycle"
        case .drive: "Drive"
        case .fast: "Fast"
        }
    }

    /// The SF Symbol beside the word in the expanded key.
    public var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .run: "figure.run"
        case .cycle: "bicycle"
        case .drive: "car.fill"
        case .fast: "gauge.with.dots.needle.67percent"
        }
    }
}
