import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

/// The watch tracker's state file, from the app's linked source: an older or newer file keeps the armed
/// state, and a file that cannot be decoded is moved aside rather than written over.
@Suite struct TrackerStateFileTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tracker-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aFileWithoutTheNewerMembersKeepsTheArmedState() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var snapshot = TrackerSnapshot()
        _ = snapshot.policy.handle(.arm, at: Date(timeIntervalSince1970: 1_781_604_000))
        snapshot.appliedConfigVersion = 4
        let data = try JSONEncoder().encode(snapshot)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["phonePosition", "outingID", "motionAnchor", "anchorAtPhone", "nudge"] { object.removeValue(forKey: key) }
        let url = root.appendingPathComponent("tracker-state.json")
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        guard case let .loaded(loaded) = TrackerStateFile(url: url).load() else {
            Issue.record("the state file did not load")
            return
        }
        #expect(loaded.policy.state == .dormant)
        #expect(loaded.appliedConfigVersion == 4)
        #expect(loaded.outingID == nil && loaded.phonePosition == nil)
    }

    @Test func anUndecodableFileIsMovedAsideAndAMissingOneIsFresh() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("tracker-state.json")
        guard case .missing = TrackerStateFile(url: url).load() else {
            Issue.record("a missing file is not reported as missing")
            return
        }
        try Data(#"{"policy": 7}"#.utf8).write(to: url)
        guard case let .setAside(_, movedTo) = TrackerStateFile(url: url).load() else {
            Issue.record("an undecodable file was not set aside")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: movedTo.path))
    }
}
