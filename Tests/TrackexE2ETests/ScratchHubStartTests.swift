import Darwin
import Foundation
import Testing
@testable import TrackexE2E

@Suite struct ScratchHubStartTests {
    /// A stand-in for the hub program that records its process ID and then never says it is listening.
    private func silentProgram(in work: URL, pidFile: URL) throws -> URL {
        let script = work.appendingPathComponent("silent-hub.sh")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 120\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test func aStartThatTimesOutLeavesNoChildRunning() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-scratch-\(UUID())")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let pidFile = work.appendingPathComponent("pid")
        let hub = try ScratchHub(binary: try silentProgram(in: work, pidFile: pidFile), directory: work.appendingPathComponent("hub"))
        hub.readinessTimeout = 1
        #expect(throws: E2EFailure.self) { try hub.start() }
        #expect(!hub.isRunning)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(text))
        // The child was reaped, so no process answers to its ID any more.
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }
}
