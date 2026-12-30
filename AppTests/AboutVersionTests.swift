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
}
