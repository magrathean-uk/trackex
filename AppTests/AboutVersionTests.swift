import Testing
@testable import Trackex

/// Design review 9 Dec B8: Settings About names the version and build from the bundle, "1.0.2 (20)".
@Suite struct VersionTextTests {
    @Test func versionAndBuildFromTheBundle() {
        let info: [String: Any] = ["CFBundleShortVersionString": "1.0.2", "CFBundleVersion": "20"]
        #expect(BuildInfo.versionText(info: info) == "1.0.2 (20)")
    }

    @Test func aMissingPartReadsUnknown() {
        #expect(BuildInfo.versionText(info: ["CFBundleVersion": "20"]) == "unknown (20)")
        #expect(BuildInfo.versionText(info: ["CFBundleShortVersionString": "1.0.2", "CFBundleVersion": ""]) == "1.0.2 (unknown)")
        #expect(BuildInfo.versionText(info: [:]) == "unknown (unknown)")
    }

    /// Support and Source code no longer share the Hub's link glyph or a blank page.
    @Test func aboutGlyphsAreDistinct() {
        let glyphs = [AboutSymbols.support, AboutSymbols.sourceCode, AboutSymbols.version, AboutSymbols.licences, AboutSymbols.privacy]
        #expect(Set(glyphs).count == glyphs.count)
        #expect(!glyphs.contains("link") && !glyphs.contains("doc"))
    }
}
