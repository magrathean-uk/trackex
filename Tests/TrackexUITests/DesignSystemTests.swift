import SwiftUI
import Testing
@testable import TrackexUI

@Suite struct DesignSystemTests {
    @Test func motionLadderRungsAreFixed() {
        #expect(TTMotionDuration.acknowledge == 0.20)
        #expect(TTMotionDuration.swap == 0.30)
        #expect(TTMotionDuration.value == 0.35)
        #expect(TTMotion.reduceMotionFadeDuration == 0.12)
        #expect(![0.20, 0.30, 0.35].contains(TTMotion.reduceMotionFadeDuration))
    }

    @Test func reduceMotionResolvesToTheFade() {
        #expect(TTMotion.acknowledge(reduceMotion: true) == TTMotion.fade)
        #expect(TTMotion.valueChange(reduceMotion: true) == TTMotion.fade)
        #expect(TTMotion.pageSlide(reduceMotion: true) == TTMotion.fade)
        #expect(TTMotion.pageSlide(reduceMotion: false) == TTMotion.pageCurve)
        #expect(TTMotion.acknowledge(reduceMotion: false) == TTMotion.acknowledgeCurve)
        #expect(!TTMotion.allowsContinuousFlyoverPlayback(reduceMotion: true))
        #expect(TTMotion.allowsContinuousFlyoverPlayback(reduceMotion: false))
    }

    @Test func everySeriesRoleHasAColour() {
        #expect(TTSeriesRole.allCases.count == 2)
        #expect(TTSeriesRole.motion.color == .trackexAccent)
        #expect(TTSeriesRole.idle.color == .textTertiary)
    }

    @Test func colourSetsShipInTheModuleBundle() throws {
        let catalogue = try #require(Bundle.module.url(forResource: "Assets", withExtension: "car"))
        #expect(FileManager.default.fileExists(atPath: catalogue.path))
    }

    @Test func spacingStaysOnTheFourPointGrid() {
        for value in [TTSpace.xs, TTSpace.s, TTSpace.m, TTSpace.l, TTSpace.xl, TTSpace.sheetBottomPadding] {
            #expect(value.truncatingRemainder(dividingBy: 4) == 0)
        }
    }

    @Test func pilotTypeTokensKeepThePlainTextStyles() {
        #expect(TTType.pilotState == Font.headline)
        #expect(TTType.pilotDetail == Font.footnote)
    }

    @Test func capsuleButtonStyleDefaultsToTheAccentCapsule() {
        let style = CapsuleButtonStyle()
        #expect(style.kind == .accent)
        #expect(style.height == TTLayout.buttonHeight)
        let control = CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget)
        #expect(control.kind == .control)
        #expect(control.height == TTLayout.minimumTapTarget)
    }

    @Test func typeTokensMatchTheDesignTable() {
        let tabular: [(Font, Font)] = [
            (TTType.heroMetric, .system(.title, weight: .semibold)),
            (TTType.metricValue, .system(.title2, weight: .semibold)),
            (TTType.metricSecondaryValue, .system(.title3, weight: .semibold)),
            (TTType.caption, .system(.caption, weight: .medium)),
            (TTType.mapPill, .system(.subheadline, weight: .semibold)),
            (TTType.mapPillDetail, .system(.caption, weight: .medium)),
            (TTType.stripLabel, .system(.caption2, weight: .semibold)),
            (TTType.watchCaption, .system(.footnote))
        ]
        for (token, base) in tabular {
            #expect(token == base.monospacedDigit())
            #expect(token != base)
        }
        let plain: [(Font, Font)] = [
            (TTType.bannerTitle, .system(.subheadline, weight: .semibold)),
            (TTType.bannerBody, .system(.footnote)),
            (TTType.watchGlyph, .system(.title2, weight: .semibold)),
            (TTType.watchState, .system(.title3, weight: .semibold)),
            (TTType.watchControl, .system(.body, weight: .semibold)),
            (TTType.footnote, .system(.footnote, weight: .medium))
        ]
        for (token, expected) in plain { #expect(token == expected) }
        #expect(TTType.heroMetric != .system(.title, design: .rounded, weight: .bold))
    }

    @Test func layoutAndRadiusTokensMatchTheDesignTable() {
        #expect(TTLayout.floatingButton == 44)
        #expect(TTLayout.mapEdgeInset == TTSpace.m)
        #expect(TTLayout.mapEdgeInset == 12)
        #expect(TTLayout.compactBarHeight == 36)
        #expect(TTLayout.compactBarInset == 4)  // a 36 pt bar centred in a 44 pt row
        #expect(TTLayout.barDivider == 16)
        #expect(TTLayout.zonePeekRows == 3)
        #expect(TTLayout.mapChromeTop == 3)
        #expect(TTLayout.minimumTapTarget - 2 * TTLayout.listRowVerticalInset == 22)  // a 22 pt line in a 44 pt row
        #expect(TTLayout.stripBarMaxHeight == 22)
        #expect(TTLayout.legendWidth == 200)
        #expect(TTLayout.zoneStroke == 1.5)
        #expect(TTLayout.zoneStrokeSelected == 3)
        #expect(TTRadius.floating == 16)
        #expect(TTRadius.card == 10)
    }

    @Test func seriesModelEmptinessIgnoresEmptyRuns() {
        let empty = TTSeriesCanvas.Model(
            series: [.init(id: "a", runs: [], role: .motion)],
            xDomain: 0...1, primaryDomain: 0...1, accessibilitySummary: "none")
        #expect(empty.isEmpty)
        let full = TTSeriesCanvas.Model(
            series: [.init(id: "a", runs: [[CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)]], role: .motion)],
            xDomain: 0...1, primaryDomain: 0...1, accessibilitySummary: "one")
        #expect(!full.isEmpty)
        #expect(full.secondaryDomain == full.primaryDomain)
    }

    @MainActor @Test func viewsConstruct() {
        _ = TTCard { Text("x") }
        _ = TTPill(verbatimText: "x")
        _ = TTChartLegendChip(role: .idle, text: "x", symbol: .hollow, dashed: true)
        _ = BackgroundGradient()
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

        init(_ token: Color, _ set: String, _ hex: UInt32, _ alpha: Double) {
            self.token = token
            self.set = set
            self.hex = hex
            self.alpha = alpha
        }
    }

    static let palette: [Swatch] = [
        Swatch(.surfaceBase, "SurfaceBase", 0x08090B, 1),
        Swatch(.surfaceRaised, "SurfaceRaised", 0x131518, 1),
        Swatch(.surfaceControl, "SurfaceControl", 0x1C1F23, 1),
        Swatch(.mapBackdrop, "MapBackdrop", 0x0B0D10, 1),
        Swatch(.textPrimary, "TextPrimary", 0xF2F3F5, 1),
        Swatch(.textSecondary, "TextSecondary", 0xA1A5AD, 1),
        Swatch(.textTertiary, "TextTertiary", 0x868B93, 1),
        Swatch(.hairline, "Hairline", 0xFFFFFF, 0.08),
        Swatch(.trackexAccent, "TrackexAccent", 0xFFA845, 1),
        Swatch(.onFill, "OnFill", 0x17100A, 1),
        Swatch(.routeGlow, "RouteGlow", 0xFF9E33, 1),
        Swatch(.statusPending, "StatusPending", 0xF4C452, 1),
        Swatch(.statusError, "StatusError", 0xFF6159, 1),
        Swatch(.statusOK, "StatusOK", 0x5FD49B, 1),
        Swatch(.speedRamp0, "SpeedRamp0", 0x7A45C8, 1),
        Swatch(.speedRamp1, "SpeedRamp1", 0xC04BAF, 1),
        Swatch(.speedRamp2, "SpeedRamp2", 0xE2486A, 1),
        Swatch(.speedRamp3, "SpeedRamp3", 0xFA8E3F, 1),
        Swatch(.speedRamp4, "SpeedRamp4", 0xFCE68E, 1)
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
    static func luminance(_ color: Color) -> Double {
        let r = color.resolve(in: EnvironmentValues())
        return 0.2126 * Double(r.linearRed) + 0.7152 * Double(r.linearGreen) + 0.0722 * Double(r.linearBlue)
    }

    static func contrast(_ a: Color, _ b: Color) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test func everyColourSetIsInTheCatalogueAndNothingElse() throws {
        let entries = try FileManager.default.contentsOfDirectory(atPath: Self.catalogue.path)
        let sets = Set(entries.filter { $0.hasSuffix(".colorset") }.map { String($0.dropLast(".colorset".count)) })
        #expect(sets == Set(Self.palette.map(\.set)))
    }

    @Test(arguments: palette.map(\.set))
    func colourSetHoldsOneValueForEveryAppearance(set: String) throws {
        let url = Self.catalogue.appending(path: "\(set).colorset/Contents.json")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let colours = try #require(json["colors"] as? [[String: Any]])
        #expect(colours.count == 1)
        #expect(colours.first?["appearances"] == nil)
        #expect(colours.first?["idiom"] as? String == "universal")
    }

    @Test func tokensResolveToTheDesignValues() {
        for entry in Self.palette {
            let resolved = entry.token.resolve(in: EnvironmentValues())
            let rgb = Self.linear(entry.hex)
            let close = abs(Double(resolved.linearRed) - rgb[0]) < 0.002
                && abs(Double(resolved.linearGreen) - rgb[1]) < 0.002
                && abs(Double(resolved.linearBlue) - rgb[2]) < 0.002
                && abs(Double(resolved.opacity) - entry.alpha) < 0.002
            #expect(close, "\(entry.set) resolves to \(resolved), not #\(String(entry.hex, radix: 16))")
        }
    }

    @Test func tokensIgnoreTheColourScheme() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        for entry in Self.palette {
            #expect(entry.token.resolve(in: light) == entry.token.resolve(in: dark), "\(entry.set)")
        }
    }

    /// Tertiary labels are small text on every surface they sit on (A11-14).
    @Test(arguments: [Color.surfaceBase, Color.surfaceRaised, Color.surfaceControl])
    func tertiaryTextMeetsAA(surface: Color) {
        #expect(Self.contrast(.textTertiary, surface) >= 4.5)
    }

    /// The slow ramp stops are graphics on the dark map and the surfaces: 3:1 (WCAG 1.4.11), and the
    /// ramp still brightens from stop to stop (A11-14).
    @Test(arguments: [Color.mapBackdrop, Color.surfaceBase, Color.surfaceRaised])
    func slowSpeedColoursStayVisible(surface: Color) {
        #expect(Self.contrast(.speedRamp0, surface) >= 3)
        #expect(Self.contrast(.speedRamp1, surface) >= 3)
        let ramp: [Color] = [.speedRamp0, .speedRamp1, .speedRamp2, .speedRamp3, .speedRamp4]
        let luminances = ramp.map(Self.luminance)
        #expect(luminances == luminances.sorted())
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

    /// The colour at the centre of a line as drawn: the halo, then the core, each added to what is
    /// beneath (`GlowRenderCore` draws with `plusLighter`), so the core opacity and halo count.
    static func drawn(_ stop: CGColor, over backdrop: [Double], base: CGFloat, visits: Int) -> [Double] {
        let colour = (stop.components ?? [0, 0, 0]).prefix(3).map(Double.init)
        let core = Double(TTRoute.coreAlpha(base: base, visits: visits))
        let halo = core * Double(TTRoute.haloAlpha)
        return (0..<3).map { min(1, min(1, backdrop[$0] + colour[$0] * halo) + colour[$0] * core) }
    }

    /// A single visit in the slowest colours, composited as drawn, stays 3:1 against the map. The
    /// backdrops are the colour set and the lightest muted-dark land the map shows.
    @Test(arguments: [UInt32(0x0B0D10), UInt32(0x131518), UInt32(0x2B2F36)])
    func slowestStopsAsDrawnReachThreeToOne(backdrop: UInt32) {
        let surface = Self.srgb(backdrop)
        for base in [TTRoute.allTimeBaseAlpha, TTRoute.dayBaseAlpha] {
            for stop in TTRoute.speedStops.prefix(2) {
                let drawn = Self.drawn(stop, over: surface, base: base, visits: 1)
                #expect(Self.contrast(drawn, surface) >= 3, "base \(base) over \(String(backdrop, radix: 16))")
            }
        }
    }

    @Test func theAllTimeBaseStillStartsBelowTheMinimum() {
        // The floor, not the base, decides a single visit; repeated visits still brighten up to opaque.
        #expect(TTRoute.coreAlpha(base: TTRoute.allTimeBaseAlpha, visits: 1) == TTRoute.minimumCoreAlpha)
        #expect(TTRoute.coreAlpha(base: TTRoute.allTimeBaseAlpha, visits: 3) == 1)
    }

    @Test(arguments: [Color.surfaceBase, Color.surfaceRaised])
    func textAndAccentKeepTheirContrast(surface: Color) {
        #expect(Self.contrast(.textPrimary, surface) >= 4.5)
        #expect(Self.contrast(.textSecondary, surface) >= 4.5)
        #expect(Self.contrast(.trackexAccent, surface) >= 3)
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
        #expect(TTUI.groupedBackground == .surfaceBase)
        #expect(TTUI.cardFill == .surfaceRaised)
        #expect(TTUI.secondaryFill == .surfaceControl)
        #expect(TTUI.systemBackground == .surfaceBase)
        #expect(TTUI.hairline == .hairline)
    }
}
