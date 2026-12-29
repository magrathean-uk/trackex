import Foundation
import Testing
import TrackexDiagnostics

@Suite("Watch contribution to the log export (#165)")
struct WatchContributionTests {
    private struct Unreachable: Error {}

    private func withRoot(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    @MainActor private func collect(
        _ root: URL, fails: Bool = false
    ) async throws -> (urls: [URL], watchIncomplete: Bool) {
        try await LogExport.collect(
            request: { if fails { throw Unreachable() } }, phone: { root.appendingPathComponent("phone.jsonl") },
            watchDirectory: root.appendingPathComponent("watch"))
    }

    private func makeWatch(_ root: URL) throws -> URL {
        let watch = root.appendingPathComponent("watch")
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)
        return watch
    }

    @Test func aSuccessfulRequestWithoutAReceivedLogIsIncomplete() async throws {
        try await withRoot { root in
            let missing = try await collect(root)
            #expect(missing.watchIncomplete)
            #expect(missing.urls.map(\.lastPathComponent) == ["phone.jsonl"])
            _ = try makeWatch(root)
            let empty = try await collect(root)
            #expect(empty.watchIncomplete)
            #expect(empty.urls.count == 1)
        }
    }

    @Test func aPathThatCannotBeListedIsIncomplete() async throws {
        try await withRoot { root in
            try Data().write(to: root.appendingPathComponent("watch"))
            let result = try await collect(root)
            #expect(result.watchIncomplete)
            #expect(result.urls.count == 1)
        }
    }

    @Test func aReceivedLogIsSharedStripped() async throws {
        try await withRoot { root in
            let watch = try makeWatch(root)
            try Data(#"{"fields":{"lat":1.5,"speed":2}}"#.utf8).write(to: watch.appendingPathComponent("a.jsonl"))
            let complete = try await collect(root)
            #expect(!complete.watchIncomplete)
            #expect(complete.urls.map(\.lastPathComponent) == ["phone.jsonl", "a.jsonl"])
            let shared = try String(contentsOf: try #require(complete.urls.last), encoding: .utf8)
            #expect(shared.contains("speed") && !shared.contains("lat"))

            let retained = try await collect(root, fails: true)
            #expect(retained.watchIncomplete)
            #expect(retained.urls.count == 2)
        }
    }

    @Test func anUnreadableEntryIsIncompleteAndTheOthersStillGo() async throws {
        try await withRoot { root in
            let watch = try makeWatch(root)
            // A directory cannot be read as a log file.
            try FileManager.default.createDirectory(
                at: watch.appendingPathComponent("a.jsonl"), withIntermediateDirectories: true)
            try Data(#"{"fields":{}}"#.utf8).write(to: watch.appendingPathComponent("b.jsonl"))
            let result = try await collect(root)
            #expect(result.watchIncomplete)
            #expect(result.urls.map(\.lastPathComponent) == ["phone.jsonl", "b.jsonl"])
        }
    }
}
