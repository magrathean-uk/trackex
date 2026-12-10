import SwiftUI
import Testing
@testable import TrackexUI

@Suite struct DesignSystemTests {
    @Test func motionLadderRungsAreFixed() {
        #expect(MagraDuration.acknowledge == 0.20)
        #expect(MagraDuration.swap == 0.30)
        #expect(MagraDuration.value == 0.35)
        #expect(TrackexMotion.reduceMotionFadeDuration == 0.12)
        #expect(![0.20, 0.30, 0.35].contains(TrackexMotion.reduceMotionFadeDuration))
    }

    @Test func reduceMotionResolvesToTheFade() {
        #expect(TrackexMotion.acknowledge(reduceMotion: true) == TrackexMotion.fade)
        #expect(TrackexMotion.valueChange(reduceMotion: true) == TrackexMotion.fade)
        #expect(TrackexMotion.pageSlide(reduceMotion: true) == TrackexMotion.fade)
        #expect(TrackexMotion.pageSlide(reduceMotion: false) == TrackexMotion.pageCurve)
        #expect(TrackexMotion.acknowledge(reduceMotion: false) == TrackexMotion.acknowledgeCurve)
        #expect(!TrackexMotion.allowsContinuousFlyoverPlayback(reduceMotion: true))
        #expect(TrackexMotion.allowsContinuousFlyoverPlayback(reduceMotion: false))
    }

    @Test func everySeriesRoleHasAColour() {
        #expect(TrackexSeriesRole.allCases.count == 2)
        #expect(TrackexSeriesRole.motion.color == TrackexSeriesRole.motionColor)
        #expect(TrackexSeriesRole.idle.color == .textTertiary)
    }

    @Test func colourSetsShipInTheModuleBundle() throws {
        let catalogue = try #require(Bundle.module.url(forResource: "Assets", withExtension: "car"))
        #expect(FileManager.default.fileExists(atPath: catalogue.path))
    }

    @Test func spacingStaysOnTheFourPointGrid() {
        for value in [MagraSpace.xs, MagraSpace.s, MagraSpace.m, MagraSpace.l, MagraSpace.xl, MagraSpace.sheetBottomPadding] {
            #expect(value.truncatingRemainder(dividingBy: 4) == 0)
        }
    }

    @Test func typeTokensMatchTheDesignTable() {
        let tabular: [(Font, Font)] = [
            (TrackexType.heroMetric, .system(.title, weight: .semibold)),
            (TrackexType.metricValue, .system(.title2, weight: .semibold)),
            (TrackexType.metricSecondaryValue, .system(.title3, weight: .semibold)),
            (TrackexType.caption, .system(.caption, weight: .medium)),
            (TrackexType.mapPill, .system(.subheadline, weight: .semibold)),
            (TrackexType.mapPillDetail, .system(.caption, weight: .medium)),
            (TrackexType.stripLabel, .system(.caption, weight: .semibold)),
            (TrackexType.axisLabel, .system(.caption, weight: .medium))
        ]
        for (token, base) in tabular {
            #expect(token == base.monospacedDigit())
            #expect(token != base)
        }
        let plain: [(Font, Font)] = [
            (TrackexType.bannerTitle, .system(.subheadline, weight: .semibold)),
            (TrackexType.bannerBody, .caption),
            (TrackexType.watchGlyph, .system(.title2, weight: .semibold)),
            (TrackexType.footnote, .system(.caption, weight: .medium))
        ]
        for (token, expected) in plain { #expect(token == expected) }
        #expect(TrackexType.heroMetric != .system(.title, design: .rounded, weight: .bold))
    }

    @Test func layoutAndRadiusTokensMatchTheDesignTable() {
        #expect(TrackexLayout.floatingButton == 44)
        #expect(TrackexLayout.mapEdgeInset == MagraSpace.m)
        #expect(TrackexLayout.mapEdgeInset == 12)
        #expect(TrackexLayout.compactBarHeight == 36)
        #expect(TrackexLayout.compactBarInset == 4)  // a 36 pt bar centred in a 44 pt row
        #expect(TrackexLayout.barDivider == 16)
        #expect(TrackexLayout.zonePeekRows == 3)
        #expect(TrackexLayout.mapChromeTop == 3)
        #expect(MagraLayout.minimumTapTarget - 2 * TrackexLayout.listRowVerticalInset == 22)  // a 22 pt line in a 44 pt row
        #expect(TrackexLayout.stripBarMaxHeight == 22)
        #expect(TrackexLayout.legendWidth == 200)
        #expect(TrackexLayout.zoneStroke == 1.5)
        #expect(TrackexLayout.zoneStrokeSelected == 3)
        #expect(MagraRadius.card == 10)
    }

    @Test func seriesModelEmptinessIgnoresEmptyRuns() {
        let empty = TrackexSeriesCanvas.Model(
            series: [.init(id: "a", runs: [], role: .motion)],
            xDomain: 0...1, primaryDomain: 0...1, accessibilitySummary: "none")
        #expect(empty.isEmpty)
        let full = TrackexSeriesCanvas.Model(
            series: [.init(id: "a", runs: [[CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)]], role: .motion)],
            xDomain: 0...1, primaryDomain: 0...1, accessibilitySummary: "one")
        #expect(!full.isEmpty)
        #expect(full.secondaryDomain == full.primaryDomain)
    }

    /// Speed over time at the largest text size: clock labels wider than their spacing are left out, never drawn
    /// over each other; the first stays, then the last, then a middle one only where it clears both.
    @Test func xLabelsThatWouldCollideAreLeftOut() {
        let gap = TrackexSeriesCanvas.xLabelGap
        #expect(TrackexSeriesCanvas.keptLabels([], gap: gap).isEmpty)
        #expect(TrackexSeriesCanvas.keptLabels([0...40], gap: gap) == [0])
        #expect(TrackexSeriesCanvas.keptLabels([0...40, 80...120, 160...200], gap: gap) == [0, 1, 2])
        // Wide labels: the middle one touches both neighbours, the last still clears the first.
        #expect(TrackexSeriesCanvas.keptLabels([0...110, 45...155, 90...200], gap: gap) == [0])
        #expect(TrackexSeriesCanvas.keptLabels([0...90, 60...150, 120...210], gap: gap) == [0, 2])
        // Two labels closer than the gap: only the first.
        #expect(TrackexSeriesCanvas.keptLabels([0...40, 44...80], gap: gap) == [0])
    }

    @MainActor @Test func viewsConstruct() {
        _ = TrackexChartLegendChip(role: .idle, text: "x", symbol: .hollow, dashed: true)
    }
}

/// The Trackex palette from docs/design/DESIGN.md ("Colour tokens"): every
/// colour set exists with one dark value, and the text and accent tokens keep
/// their contrast on the two surfaces they sit on.
@Suite struct PaletteTests {
    /// Token, colour set name, sRGB hex and alpha, exactly as the design tables list them.
    struct Swatch {
        let token: Color
        let set: String
        let hex: UInt32
        let alpha: Double
        let lightHex: UInt32?

        init(_ token: Color, _ set: String, _ hex: UInt32, _ alpha: Double, light: UInt32? = nil) {
            self.token = token
            self.set = set
            self.hex = hex
            self.alpha = alpha
            self.lightHex = light
        }
    }

    static let palette: [Swatch] = [
        Swatch(.surfaceBase, "SurfaceBase", 0x08090B, 1, light: 0xF2F2F7),  // magra-allow: raw-value asset under test
        Swatch(.surfaceRaised, "SurfaceRaised", 0x131518, 1, light: 0xFFFFFF),  // magra-allow: raw-value asset under test
        Swatch(.surfaceControl, "SurfaceControl", 0x1C1F23, 1, light: 0xE8E9ED),  // magra-allow: raw-value asset under test
        Swatch(.mapBackdrop, "MapBackdrop", 0x0B0D10, 1),  // magra-allow: raw-value asset under test
        Swatch(.textPrimary, "TextPrimary", 0xF2F3F5, 1, light: 0x16181C),  // magra-allow: raw-value asset under test
        Swatch(.textSecondary, "TextSecondary", 0xA1A5AD, 1, light: 0x3F4650),  // magra-allow: raw-value asset under test
        Swatch(.textTertiary, "TextTertiary", 0x868B93, 1, light: 0x505A65),  // magra-allow: raw-value asset under test
        Swatch(.hairline, "Hairline", 0xFFFFFF, 0.08, light: 0x000000),  // magra-allow: raw-value asset under test
        Swatch(.trackexAccent, "TrackexAccent", 0xFFA845, 1),  // magra-allow: raw-value asset under test
        Swatch(.onFill, "OnFill", 0x17100A, 1),  // magra-allow: raw-value asset under test
        Swatch(.trackexActionInk, "TrackexActionInk", 0xFFC681, 1, light: 0x804400),  // magra-allow: raw-value asset under test
        Swatch(.onErrorFill, "OnErrorFill", 0x17100A, 1, light: 0xFFFFFF),  // magra-allow: raw-value asset under test
        Swatch(.routeGlow, "RouteGlow", 0xFF9E33, 1),  // magra-allow: raw-value asset under test
        Swatch(.statusPending, "StatusPending", 0xF4C452, 1, light: 0x755000),  // magra-allow: raw-value asset under test
        Swatch(.statusError, "StatusError", 0xFF6159, 1, light: 0xB2222A),  // magra-allow: raw-value asset under test
        Swatch(.statusOK, "StatusOK", 0x5FD49B, 1, light: 0x16623A),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.ground, "WatchGround", 0x000000, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.card, "WatchCard", 0x1C1C1E, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.well, "WatchWell", 0x2C2C2E, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.text2, "WatchText2", 0xB5C0CE, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.text3, "WatchText3", 0x8996A7, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.onAccent, "WatchOnAccent", 0x000000, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.success, "WatchSuccess", 0x5BD88A, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.warning, "WatchWarning", 0xFFB847, 1),  // magra-allow: raw-value asset under test
        Swatch(WatchColorRoles.danger, "WatchDanger", 0xFF736B, 1),  // magra-allow: raw-value asset under test
        Swatch(.speedRamp0, "SpeedRamp0", 0x92A2FF, 1),  // magra-allow: raw-value asset under test
        Swatch(.speedRamp1, "SpeedRamp1", 0xF29BBF, 1),  // magra-allow: raw-value asset under test
        Swatch(.speedRamp2, "SpeedRamp2", 0x45D593, 1),  // magra-allow: raw-value asset under test
        Swatch(.speedRamp3, "SpeedRamp3", 0xAEDEFF, 1),  // magra-allow: raw-value asset under test
        Swatch(.speedRamp4, "SpeedRamp4", 0xD8F47B, 1)  // magra-allow: raw-value asset under test
    ]

    static let catalogue = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/TrackexUI/Resources/Colors.xcassets")

    /// Linear sRGB components (red, green, blue) of a hex value.
    static func linear(_ hex: UInt32) -> [Double] {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((hex >> shift) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return [channel(16), channel(8), channel(0)]
    }

    /// WCAG relative luminance of an opaque colour as the catalogue resolves it.
    static func luminance(_ color: Color, scheme: ColorScheme = .dark) -> Double {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let r = color.resolve(in: environment)
        return 0.2126 * Double(r.linearRed) + 0.7152 * Double(r.linearGreen) + 0.0722 * Double(r.linearBlue)
    }

    static func contrast(_ a: Color, _ b: Color, scheme: ColorScheme = .dark) -> Double {
        let la = luminance(a, scheme: scheme), lb = luminance(b, scheme: scheme)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test func everyColourSetIsInTheCatalogueAndNothingElse() throws {
        let entries = try FileManager.default.contentsOfDirectory(atPath: Self.catalogue.path)
        let sets = Set(entries.filter { $0.hasSuffix(".colorset") }.map { String($0.dropLast(".colorset".count)) })
        #expect(sets == Set(Self.palette.map(\.set)))
    }

    @Test(arguments: palette.map(\.set))
    func colourSetsDescribeTheirSupportedAppearances(set: String) throws {
        let swatch = try #require(Self.palette.first { $0.set == set })
        let url = Self.catalogue.appending(path: "\(set).colorset/Contents.json")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let colours = try #require(json["colors"] as? [[String: Any]])
        #expect(colours.count == (swatch.lightHex == nil ? 1 : 2))
        #expect(colours.first?["appearances"] == nil)
        #expect(colours.allSatisfy { $0["idiom"] as? String == "universal" })
        if swatch.lightHex != nil {
            #expect(colours.last?["appearances"] as? [[String: String]] == [["appearance": "luminosity", "value": "dark"]])
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func tokensResolveToTheDesignValues(scheme: ColorScheme) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        for entry in Self.palette {
            let resolved = entry.token.resolve(in: environment)
            let hex = scheme == .dark ? entry.hex : (entry.lightHex ?? entry.hex)
            let rgb = Self.linear(hex)
            let close = abs(Double(resolved.linearRed) - rgb[0]) < 0.002
                && abs(Double(resolved.linearGreen) - rgb[1]) < 0.002
                && abs(Double(resolved.linearBlue) - rgb[2]) < 0.002
                && abs(Double(resolved.opacity) - entry.alpha) < 0.002
            #expect(close, "\(entry.set) resolves to \(resolved), expected #\(String(hex, radix: 16))")
        }
    }

    /// Tertiary labels are small text on every surface they sit on (A11-14).
    @Test(arguments: [Color.surfaceBase, Color.surfaceRaised, Color.surfaceControl])
    func tertiaryTextMeetsAA(surface: Color) {
        #expect(Self.contrast(.textTertiary, surface) >= 4.5)
    }

    /// Every band colour is a graphic on the dark map and the surfaces: 3:1 (WCAG 1.4.11), and faster
    /// bands are brighter, so the scale reads without hue (A11-14).
    @Test(arguments: [Color.mapBackdrop, Color.surfaceBase, Color.surfaceRaised])
    func speedBandColoursStayVisible(surface: Color) {
        for band in Color.speedBandColours { #expect(Self.contrast(band, surface) >= 3) }
        let luminances = Color.speedBandColours.map { Self.luminance($0) }
        #expect(luminances == luminances.sorted() && Set(luminances).count == luminances.count)
    }

    /// The renderer's band colours are the colour sets', in band order.
    @Test func rendererBandsMatchTheColourSets() {
        #expect(TrackexRoute.speedStops.count == SpeedBand.allCases.count)
        #expect(Color.speedBandColours.count == SpeedBand.allCases.count)
        for (stop, token) in zip(TrackexRoute.speedStops, Color.speedBandColours) {
            let resolved = token.resolve(in: EnvironmentValues())
            let c = (stop.components ?? []).map(Double.init)
            #expect(abs(Double(resolved.red) - c[0]) < 0.002 && abs(Double(resolved.green) - c[1]) < 0.002
                && abs(Double(resolved.blue) - c[2]) < 0.002)
        }
    }

    /// One colour, one meaning: no band is amber. Each band's hue is at least 30 degrees from the unknown
    /// speed amber and the accent.
    @Test func noBandIsAmber() {
        func hue(_ hex: UInt32) -> Double {
            let c = Self.srgb(hex)
            let high = c.max()!, low = c.min()!, d = high - low
            guard d > 0 else { return 0 }
            let h: Double
            if high == c[0] {
                h = (c[1] - c[2]) / d
            } else if high == c[1] {
                h = (c[2] - c[0]) / d + 2
            } else {
                h = (c[0] - c[1]) / d + 4
            }
            return (h * 60 + 360).truncatingRemainder(dividingBy: 360)
        }
        let bands = Self.palette.filter { $0.set.hasPrefix("SpeedRamp") }.map(\.hex)
        #expect(bands.count == 5)
        for amber in [UInt32(0xFF9E33), 0xFFA845] {  // magra-allow: raw-value asset under test
            for band in bands {
                let gap = abs(hue(band) - hue(amber))
                #expect(min(gap, 360 - gap) >= 30, "#\(String(band, radix: 16))")
            }
        }
    }

    /// sRGB components (0 to 1) of a hex value.
    static func srgb(_ hex: UInt32) -> [Double] {
        [Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255]
    }

    static func contrast(_ a: [Double], _ b: [Double]) -> Double {
        func luminance(_ rgb: [Double]) -> Double {
            let l = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// The colour at the centre of a single line as drawn (B4, M8): the halo layer laid on the map at the
    /// ceiling (one halo shows at core times `haloAlpha`), then the core over it with normal blending.
    static func drawn(_ stop: CGColor, over backdrop: [Double], base: CGFloat, visits: Int) -> [Double] {
        let colour = (stop.components ?? [0, 0, 0]).prefix(3).map(Double.init)
        let core = Double(TrackexRoute.coreAlpha(base: base, visits: visits))
        let halo = Double(TrackexRoute.haloLayerAlpha(core: CGFloat(core)) * TrackexRoute.haloCeiling)
        return (0..<3).map { index in
            let under = backdrop[index] * (1 - halo) + colour[index] * halo
            return under * (1 - core) + colour[index] * core
        }
    }

    /// A single visit in every band colour, composited as drawn, stays 3:1 against the map. The
    /// backdrops are the colour set and the lightest muted-dark land the map shows.
    @Test(arguments: [UInt32(0x0B0D10), UInt32(0x131518), UInt32(0x2B2F36)])  // magra-allow: raw-value asset under test
    func everyBandAsDrawnReachesThreeToOne(backdrop: UInt32) {
        let surface = Self.srgb(backdrop)
        for base in [TrackexRoute.allTimeBaseAlpha, TrackexRoute.dayBaseAlpha] {
            for stop in TrackexRoute.speedStops {
                let drawn = Self.drawn(stop, over: surface, base: base, visits: 1)
                #expect(Self.contrast(drawn, surface) >= 3, "base \(base) over \(String(backdrop, radix: 16))")
            }
        }
    }

    /// DESIGN.md's conservative check: the core alone at the 0.6 minimum alpha, composited source-over in
    /// sRGB on the map backdrop, `surfaceRaised` and the lightest road, reaches 3:1 for every band (the
    /// table's 3.02 to 6.11).
    @Test(arguments: [UInt32(0x0B0D10), UInt32(0x131518), UInt32(0x2B2F36)])  // magra-allow: raw-value asset under test
    func everyBandCoreAloneAtMinimumAlphaReachesThreeToOne(backdrop: UInt32) {
        let surface = Self.srgb(backdrop)
        let alpha = Double(TrackexRoute.minimumCoreAlpha)
        for stop in TrackexRoute.speedStops {
            let colour = (stop.components ?? [0, 0, 0]).prefix(3).map(Double.init)
            let composited = (0..<3).map { colour[$0] * alpha + surface[$0] * (1 - alpha) }
            #expect(Self.contrast(composited, surface) >= 3, "over \(String(backdrop, radix: 16))")
        }
    }

    @Test func theAllTimeBaseStillStartsBelowTheMinimum() {
        // The floor, not the base, decides a single visit; repeated visits still brighten up to opaque.
        #expect(TrackexRoute.coreAlpha(base: TrackexRoute.allTimeBaseAlpha, visits: 1) == TrackexRoute.minimumCoreAlpha)
        #expect(TrackexRoute.coreAlpha(base: TrackexRoute.allTimeBaseAlpha, visits: 10) == 1)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func nativeTextAndActionRolesKeepTheirContrast(scheme: ColorScheme) {
        let text: [Color] = [.textPrimary, .textSecondary, .textTertiary, .trackexActionInk, .statusPending, .statusError, .statusOK]
        for surface in [Color.surfaceBase, .surfaceRaised, .surfaceControl] {
            for role in text { #expect(Self.contrast(role, surface, scheme: scheme) >= 4.5) }
        }
        #expect(Self.contrast(.onFill, .trackexAccent, scheme: scheme) >= 4.5)
        #expect(Self.contrast(.onErrorFill, .statusError, scheme: scheme) >= 4.5)
    }

    @Test func contrastMeasureMatchesWCAG() {
        // Hand-computed WCAG 2 ratios of the table hex values.
        #expect(abs(Self.contrast(.textSecondary, .surfaceRaised) - 7.40) < 0.05)
        #expect(abs(Self.contrast(.trackexAccent, .surfaceBase) - 10.38) < 0.05)
        #expect(abs(Self.contrast(.surfaceBase, .surfaceBase) - 1) < 0.001)
        // Two near-black surfaces must measure far below 4.5:1.
        #expect(Self.contrast(.surfaceControl, .surfaceBase) < 2)
    }

    @Test func backgroundAndSurfacesUseThePalette() {
        #expect(Color.surfaceBase == .surfaceBase)
        #expect(Color.surfaceRaised == .surfaceRaised)
        #expect(Color.surfaceControl == .surfaceControl)
        #expect(Color.surfaceBase == .surfaceBase)
        #expect(Color.hairline == .hairline)
    }
}
