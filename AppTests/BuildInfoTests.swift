import Foundation
import Testing
import TrackexCore
@testable import Trackex

@Suite struct BuildInfoTests {
    /// A bundle on disk whose Info.plist holds `info` and nothing about this build.
    private func identity(of info: [String: String]) throws -> BuildIdentity {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-buildinfo-\(UUID().uuidString).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: root.appendingPathComponent("Info.plist"))
        return BuildInfo.identity(bundle: try #require(Bundle(url: root)))
    }

    @Test func readsBuildAndCommitFromTheirOwnKeys() throws {
        let read = try identity(of: ["CFBundleVersion": "4177", "TrackexCommit": "feedface0000"])
        #expect(read.device == .phone)
        #expect(read.buildNumber == "4177")
        #expect(read.commit == "feedface0000")
    }

    @Test func aMissingOrEmptyKeyReadsUnknown() throws {
        let noBuild = try identity(of: ["TrackexCommit": "feedface0000"])
        #expect(noBuild.buildNumber == "unknown" && noBuild.commit == "feedface0000")
        let noCommit = try identity(of: ["CFBundleVersion": "4177"])
        #expect(noCommit.buildNumber == "4177" && noCommit.commit == "unknown")
        let empty = try identity(of: ["CFBundleVersion": "", "TrackexCommit": ""])
        #expect(empty.buildNumber == "unknown" && empty.commit == "unknown")
    }

    /// The app's own Info.plist: both keys are there and filled in by the build. An unstamped build's commit is
    /// the word "unknown", so the keys themselves are read, not only the identity.
    @Test func theAppCarriesBothKeys() throws {
        let build = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let commit = try #require(Bundle.main.object(forInfoDictionaryKey: "TrackexCommit") as? String)
        #expect(!build.isEmpty && build.allSatisfy { $0.isNumber || $0 == "." })
        #expect(commit == "unknown" || (!commit.isEmpty && commit.allSatisfy(\.isHexDigit)))
        let read = BuildInfo.identity()
        #expect(read.buildNumber == build && read.commit == commit)
    }
}
