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

    /// A scratch hub whose program is `script`, with a certificate and key already moved aside.
    private func hubWithoutCertificate(in work: URL, script: String) throws -> ScratchHub {
        let program = work.appendingPathComponent("stand-in-hub.sh")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let hub = try ScratchHub(binary: program, directory: work.appendingPathComponent("hub"))
        for name in ["trackex-hub-cert.pem", "trackex-hub-key.pem"] {
            try Data().write(to: hub.directory.appendingPathComponent("data/\(name)"))
        }
        try hub.takeCertificateAway()
        return hub
    }

    @Test func aHubThatStartsWithoutItsCertificateFailsTheCheck() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-scratch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: work) }
        let hub = try hubWithoutCertificate(in: work, script: "echo listening on; exec sleep 120")
        let failure = #expect(throws: E2EFailure.self) { try hub.expectStartRefusedWithoutCertificate() }
        #expect(failure?.description.contains("started without its certificate") == true)
        #expect(!hub.isRunning)
    }

    @Test func aRefusalWithoutAClearMessageFailsTheCheck() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-scratch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: work) }
        let hub = try hubWithoutCertificate(in: work, script: "echo cannot start; exit 1")
        let failure = #expect(throws: E2EFailure.self) { try hub.expectStartRefusedWithoutCertificate() }
        #expect(failure?.description.contains("the refusal lacks") == true)
        #expect(!hub.isRunning)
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
