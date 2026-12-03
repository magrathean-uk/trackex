import Foundation
import SwiftUI
import Testing
@testable import TrackexUI

/// The magra adoption (wave 1): the product accent in magra.config.json passes the kit's contrast check, keeps
/// Trackex's orange, and the watch-safe token mirror matches the kit it stands in for.
@Suite struct MagraAdoptionTests {
    /// The repository root, from this file's path (Tests/TrackexUITests/<file>).
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The accent pair as magra.config.json states it (the source of the generated MagraConfig.swift).
    static func configuredAccent() throws -> (light: UInt32, dark: UInt32) {
        let data = try Data(contentsOf: root.appending(path: "magra.config.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let accent = try #require(object["accent"] as? [String: String])
        func hex(_ key: String) throws -> UInt32 {
            let text = try #require(accent[key])
            #expect(text.hasPrefix("#") && text.count == 7, "\(key) is #RRGGBB")
            return try #require(UInt32(text.dropFirst(), radix: 16))
        }
        return (try hex("light"), try hex("dark"))
    }

    /// Hue in degrees of a 0xRRGGBB value.
    static func hue(_ value: UInt32) -> Double {
        let r = Double((value >> 16) & 0xFF) / 255, g = Double((value >> 8) & 0xFF) / 255, b = Double(value & 0xFF) / 255
        let high = max(r, g, b), low = min(r, g, b), d = high - low
        guard d > 0 else { return 0 }
        let h: Double
        if high == r {
            h = (g - b) / d
        } else if high == g {
            h = (b - r) / d + 2
        } else {
            h = (r - g) / d + 4
        }
        return (h * 60 + 360).truncatingRemainder(dividingBy: 360)
    }

    @Test func configuredAccentKeepsTrackexOrange() throws {
        let accent = try Self.configuredAccent()
        for value in [accent.light, accent.dark] {
            #expect((25...40).contains(Self.hue(value)), "#\(String(value, radix: 16)) stays orange")
        }
    }

    #if canImport(MagraUI)
    @Test func configuredAccentPassesMagraContrast() throws {
        let accent = try Self.configuredAccent()
        let problems = MagraAccent.custom(light: accent.light, dark: accent.dark).contrastProblems
        #expect(problems.isEmpty, "\(problems)")
    }

    @Test func chartMotionSeriesUsesTheConfiguredAccent() throws {
        let accent = try Self.configuredAccent()
        #expect(TrackexSeriesRole.motionAccent == MagraAccent.custom(light: accent.light, dark: accent.dark))
        // A chart mark needs 3:1 on the card in both appearances.
        #expect(MagraContrast.ratio(accent.light, MagraContrast.cardLight) >= 3)
        #expect(MagraContrast.ratio(accent.dark, MagraContrast.cardDark) >= 3)
    }

    @Test func watchMirrorMatchesTheKit() {
        #expect(WatchMagraSpace.xs == MagraSpace.xs)
        #expect(WatchMagraSpace.s == MagraSpace.s)
        #expect(WatchMagraSpace.m == MagraSpace.m)
        #expect(WatchMagraSpace.l == MagraSpace.l)
        #expect(WatchMagraSpace.xl == MagraSpace.xl)
        #expect(WatchMagraSpace.screenPadding == MagraSpace.screenPadding)
        #expect(WatchMagraSpace.sectionSpacing == MagraSpace.sectionSpacing)
        #expect(WatchMagraSpace.cardPadding == MagraSpace.cardPadding)
        #expect(WatchMagraSpace.tileGrid == MagraSpace.tileGrid)
        #expect(WatchMagraSpace.sheetBottomPadding == MagraSpace.sheetBottomPadding)
        #expect(WatchMagraSpace.stack == MagraSpace.stack)
        #expect(WatchMagraSpace.heroSpacing == MagraSpace.heroSpacing)

        #expect(WatchMagraRadius.card == MagraRadius.card)
        #expect(WatchMagraRadius.chartBar == MagraRadius.chartBar)
        #expect(WatchMagraRadius.settingsTile == MagraRadius.settingsTile)

        #expect(WatchMagraLayout.minimumTapTarget == MagraLayout.minimumTapTarget)
        #expect(WatchMagraLayout.buttonHeight == MagraLayout.buttonHeight)
        #expect(WatchMagraLayout.rowMinHeight == MagraLayout.rowMinHeight)
        #expect(WatchMagraLayout.contentMaxWidth == MagraLayout.contentMaxWidth)
        #expect(WatchMagraLayout.hairlineWidth == MagraLayout.hairlineWidth)

        #expect(WatchMagraOpacity.tint == MagraOpacity.tint)
        #expect(WatchMagraOpacity.medium == MagraOpacity.medium)
        #expect(WatchMagraOpacity.pressShift == MagraOpacity.pressShift)
        #expect(WatchMagraOpacity.reducedMotionFill == MagraOpacity.reducedMotionFill)

        #expect(WatchMagraDuration.acknowledge == MagraDuration.acknowledge)
        #expect(WatchMagraDuration.swap == MagraDuration.swap)
        #expect(WatchMagraDuration.value == MagraDuration.value)
        #expect(WatchMagraDuration.showcase == MagraDuration.showcase)
        #expect(WatchMagraDuration.reducedFade == MagraDuration.reducedFade)
        #expect(WatchMagraDuration.busyMinimum == MagraDuration.busyMinimum)
        #expect(WatchMagraDuration.confirmation == MagraDuration.confirmation)

        let fonts: [(Font, Font)] = [
            (WatchMagraType.pageTitle, MagraType.pageTitle), (WatchMagraType.sheetTitle, MagraType.sheetTitle),
            (WatchMagraType.section, MagraType.section), (WatchMagraType.cardTitle, MagraType.cardTitle),
            (WatchMagraType.body, MagraType.body), (WatchMagraType.bodyEmphasized, MagraType.bodyEmphasized),
            (WatchMagraType.subtitle, MagraType.subtitle), (WatchMagraType.label, MagraType.label),
            (WatchMagraType.caption, MagraType.caption), (WatchMagraType.footnote, MagraType.footnote),
            (WatchMagraType.code, MagraType.code)
        ]
        for (mirror, kit) in fonts { #expect(mirror == kit) }
    }

    /// The Watch colour roles are the kit's dark roles: text, status and on-accent ink resolve like `MagraColor` in
    /// dark, the ground, card and well match the kit's dark app surfaces and the accent is the configured dark accent.
    @MainActor @Test func watchColourRolesMatchTheKit() throws {
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        func components(_ color: Color) -> [Double] {
            let r = color.resolve(in: dark)
            return [Double(r.red), Double(r.green), Double(r.blue), Double(r.opacity)]
        }
        func components(_ hex: UInt32) -> [Double] {
            [Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255, 1]
        }
        func same(_ a: [Double], _ b: [Double]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) < 0.002 } }
        let kitRoles: KeyValuePairs<String, (watch: Color, kit: Color)> = [
            "text": (WatchColorRoles.text, MagraColor.text), "text2": (WatchColorRoles.text2, MagraColor.text2),
            "text3": (WatchColorRoles.text3, MagraColor.text3), "onAccent": (WatchColorRoles.onAccent, MagraColor.onAccent),
            "success": (WatchColorRoles.success, MagraColor.success),
            "warning": (WatchColorRoles.warning, MagraColor.warning), "danger": (WatchColorRoles.danger, MagraColor.danger)
        ]
        for (name, pair) in kitRoles { #expect(same(components(pair.watch), components(pair.kit)), "\(name)") }
        let surfaces: KeyValuePairs<String, (watch: Color, hex: UInt32)> = [
            "ground": (WatchColorRoles.ground, MagraContrast.groundDark), "card": (WatchColorRoles.card, MagraContrast.cardDark),
            "well": (WatchColorRoles.well, MagraContrast.wellDark), "accent": (WatchColorRoles.accent, try Self.configuredAccent().dark)
        ]
        for (name, pair) in surfaces { #expect(same(components(pair.watch), components(pair.hex)), "\(name)") }
    }

    @MainActor @Test func magraComponentsConstruct() {
        _ = MagraCard { Text("x") }
        _ = MagraEmptyState("x", message: "y", icon: .mapPin)
        _ = MagraStatus("Sent", tone: .success)
    }
    #endif
}
