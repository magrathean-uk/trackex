import CoreGraphics
import Foundation

/// Route colour and glow tokens (docs/design/DESIGN.md, "Speed bands"). The renderer needs
/// `CGColor`s on the macOS test host, so the bands live here as well as in the colour sets;
/// the renderer, the legend and the day route read only these.
public enum TrackexRoute {
    // MARK: Glow geometry

    /// Width of a line's core on the all-time map at city zoom, in points (the widest tier, `allTimeStroke`).
    public static let allTimeLineWidth: CGFloat = 2.5
    /// The floor of a line's core alpha on the all-time map; visits raise it by bucket (`coreAlpha`).
    public static let allTimeBaseAlpha: CGFloat = 0.35
    /// Width of a line's core on the day route, in points.
    public static let dayLineWidth: CGFloat = 2.5
    /// Alpha of the day route.
    public static let dayBaseAlpha: CGFloat = 0.9
    /// The halo is this many times as wide as the core (day route and the all-time city tier).
    public static let haloWidthFactor: CGFloat = 3
    /// The halo's alpha relative to the core's.
    public static let haloAlpha: CGFloat = 0.4
    /// The faintest a line's core is drawn, so a single visit in the slowest colour still reaches 3:1
    /// against the dark map with its halo (A11-14).
    public static let minimumCoreAlpha: CGFloat = 0.6

    // MARK: Width by zoom tier (M7, A3)

    /// The all-time line at one zoom tier: core width and halo width in screen points (halo 0: none).
    public struct AllTimeStroke: Sendable, Equatable {
        public var coreWidth: CGFloat
        public var haloWidth: CGFloat
    }

    /// MapKit zooms where the tiers start: region from 11, city from 13; below 11 is overview.
    public static let allTimeTierZooms: (region: Double, city: Double) = (11, 13)
    /// The lowest zoom with a halo. Below it a phone shows about 25 km or more across, its labels are town and
    /// road names, and a 5 pt halo merges neighbouring routes into one band over their glyphs (A3).
    public static var haloMinimumZoom: Double { allTimeTierZooms.region }

    /// The all-time line at MapKit zoom `zoom` (20 + log2 of the zoom scale, 256-point tiles): constant on
    /// screen within a tier. Overview 1.5 pt and no halo, region 2 pt with a 2.5x halo, city 2.5 pt with a 3x halo.
    public static func allTimeStroke(zoom: Double) -> AllTimeStroke {
        if zoom >= allTimeTierZooms.city {
            return AllTimeStroke(coreWidth: allTimeLineWidth, haloWidth: allTimeLineWidth * haloWidthFactor)
        }
        if zoom >= allTimeTierZooms.region { return AllTimeStroke(coreWidth: 2, haloWidth: 5) }
        return AllTimeStroke(coreWidth: 1.5, haloWidth: 0)
    }

    /// As `allTimeStroke(zoom:)` for a MapKit zoom scale (screen points per map point).
    public static func allTimeStroke(zoomScale: CGFloat) -> AllTimeStroke {
        guard zoomScale > 0 else { return allTimeStroke(zoom: allTimeTierZooms.city) }
        return allTimeStroke(zoom: 20 + log2(Double(zoomScale)))
    }

    /// The widest the all-time line reaches on screen (the city halo), for repaint margins.
    public static var allTimeMaximumReach: CGFloat { allTimeLineWidth * haloWidthFactor }

    // MARK: Visits and blending (B4, M8)

    /// The fewest visits of each brightness bucket: one visit, 2 to 3, 4 to 9, 10 and more. Within a band
    /// the bucket sets the core alpha; a band's colour never changes with visits.
    public static let visitBucketFloors: [Int] = [1, 2, 4, 10]
    /// The core alpha of each visit bucket, from `minimumCoreAlpha` to opaque.
    public static let visitBucketAlphas: [CGFloat] = [minimumCoreAlpha, 0.75, 0.9, 1]

    /// The brightness bucket of `visits` (index into `visitBucketAlphas`).
    public static func visitBucket(_ visits: Int) -> Int {
        visitBucketFloors.lastIndex { visits >= $0 } ?? 0
    }

    /// A line's core alpha: its visit bucket's alpha, never below `base` (the day route's 0.9 holds for a
    /// single visit), at most 1.
    public static func coreAlpha(base: CGFloat, visits: Int) -> CGFloat {
        min(1, max(base, visitBucketAlphas[visitBucket(max(1, visits))]))
    }

    /// The most the halos add over the map, however many overlap: they pile up (source-over, band order) in a
    /// layer of their own that is laid on the map at this alpha, so a busy centre never turns white. A single
    /// halo keeps its alpha (`haloLayerAlpha`).
    public static let haloCeiling: CGFloat = 0.5

    /// The alpha a halo is drawn at inside the halo layer, so that once the layer is laid at `haloCeiling` a
    /// single halo shows at `coreAlpha * haloAlpha`.
    public static func haloLayerAlpha(core: CGFloat) -> CGFloat {
        min(1, core * haloAlpha / haloCeiling)
    }

    /// The order cores are drawn in, with normal blending so overlapping routes keep their hue: unknown speed
    /// first, then the bands slow to fast (the faster band on top), within a band the dimmer bucket first.
    public static func drawRank(band: SpeedBand?) -> Int {
        band.map { $0.rawValue + 1 } ?? 0
    }

    // MARK: Colour

    /// The all-time glow colour (`routeGlow`, `#FF9E33`); also the fallback for an unknown speed.
    public static let glow = CGColor(srgbRed: 1.0, green: 0x9E / 255, blue: 0x33 / 255, alpha: 1)

    /// A8: the Day map's trip start and end marks (an open ring and a filled square: shape, not colour, tells
    /// them apart), near-white with a dark edge so they read on any band colour and on the dark map.
    public static let tripMark = CGColor(srgbRed: 0xF2 / 255, green: 0xF4 / 255, blue: 0xF7 / 255, alpha: 1)
    public static let tripMarkEdge = CGColor(srgbRed: 0x0B / 255, green: 0x0D / 255, blue: 0x10 / 255, alpha: 1)
    /// The marks' half size on screen, in points.
    public static let tripMarkRadius: CGFloat = 4.5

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
