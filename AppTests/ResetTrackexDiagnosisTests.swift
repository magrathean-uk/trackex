import Foundation
import Testing
import TrackexHubClient
import TrackexImport
import TrackexWatchSync
@testable import Trackex

/// The failure screen and reset log name the step and its error code, and the erase paths found on the
/// owner's phone (fix1210) finish.
@Suite @MainActor struct ResetTrackexDiagnosisTests {
    @Test func aFailedStepCarriesItsCodeIntoTheResultAndTheLog() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = ResetMarker(url: directory.appendingPathComponent("reset.json"))
        let log = ResetLog(url: directory.appendingPathComponent("reset-log.txt"))
        let reset = ResetTrackex(marker: marker, request: WatchErase(), log: log) { step in
            if step == .clearZones { throw KeychainStoreError.status(-34_018) }
            if step == .eraseFiles { throw ResetFileFailure(place: "Caches", underlying: CocoaError(.fileWriteNoPermission)) }
            return nil
        }

        let result = await reset.run()
        #expect(result.failures == [
            ResetTrackex.Failure(step: .eraseFiles, code: "NSCocoaErrorDomain 513 at Caches"),
            ResetTrackex.Failure(step: .clearZones, code: "OSStatus -34018")
        ])
        #expect(try marker.pending() != nil)
        let text = log.text
        #expect(text.contains("clearZones failed OSStatus -34018"))
        #expect(text.contains("eraseFiles failed NSCocoaErrorDomain 513 at Caches"))
        #expect(text.contains("finish skipped"))
    }

    @Test func aResumedRunAppendsAndAFinishedLogStartsAfresh() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = ResetMarker(url: directory.appendingPathComponent("reset.json"))
        let log = ResetLog(url: directory.appendingPathComponent("reset-log.txt"))
        let request = WatchErase()
        var failing = true
        let reset = ResetTrackex(marker: marker, request: request, log: log) { step in
            if step == .clearPairing, failing { throw KeychainStoreError.status(-25_308) }
            return step == .eraseWatch ? .queued : nil
        }

        #expect(await reset.run().failed == [.clearPairing])
        failing = false
        let result = await reset.run()
        #expect(result.failures.isEmpty)
        #expect(try marker.pending() == nil)
        let text = log.text
        #expect(text.contains("clearPairing failed OSStatus -25308"))
        #expect(text.contains("eraseWatch ok queued"))
        #expect(text.hasSuffix("finish ok\n"))
        for step in ResetTrackex.Step.allCases { #expect(text.contains("\(step) ok")) }

        _ = await reset.run()
        #expect(!log.text.contains("failed"), "a run after a finished reset starts a new log")
    }

    @Test func eraseEmptiesSystemRootsAndRemovesOwnedFolders() throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FileManager.default
        let support = directory.appendingPathComponent("Application Support/Trackex")
        let caches = directory.appendingPathComponent("Caches")
        let tmp = directory.appendingPathComponent("tmp")
        try manager.createDirectory(at: support.appendingPathComponent("history-cache"), withIntermediateDirectories: true)
        try manager.createDirectory(at: caches.appendingPathComponent("com.magrathean.trackex"), withIntermediateDirectories: true)
        try Data([1]).write(to: caches.appendingPathComponent("tiles.bin"))
        try manager.createDirectory(at: tmp, withIntermediateDirectories: true)
        try Data([1]).write(to: tmp.appendingPathComponent("export.gpx"))
        let missingPilot = directory.appendingPathComponent("Application Support/Pilot")

        try ResetTrackex.eraseFiles(owned: [support, missingPilot],
                                    emptied: [caches, tmp, directory.appendingPathComponent("Documents")],
                                    manager: manager)

        #expect(!manager.fileExists(atPath: support.path))
        #expect(manager.fileExists(atPath: caches.path), "the system's Caches folder stays")
        #expect(try manager.contentsOfDirectory(atPath: caches.path).isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: tmp.path).isEmpty)
    }

    /// On a phone the sandbox refuses to remove the container's own Caches and Documents folders (Cocoa 513,
    /// POSIX EPERM) after their contents are gone; the first erase removed those roots and so always failed
    /// there. A read-only parent stands in for the sandbox rule.
    @Test func aRootTheSandboxWillNotRemoveIsEmptiedAndTheEraseFinishes() throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        let manager = FileManager.default
        let container = directory.appendingPathComponent("container")
        let caches = container.appendingPathComponent("Caches")
        try manager.createDirectory(at: caches.appendingPathComponent("com.magrathean.trackex"), withIntermediateDirectories: true)
        try Data([1]).write(to: caches.appendingPathComponent("com.magrathean.trackex/tiles.bin"))
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: container.path)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: container.path)
            try? manager.removeItem(at: directory)
        }
        #expect(throws: (any Error).self, "removing the root itself is refused") { try manager.removeItem(at: caches) }

        try ResetTrackex.eraseFiles(owned: [], emptied: [caches], manager: manager)

        #expect(try manager.contentsOfDirectory(atPath: caches.path).isEmpty)
    }

    /// A system service's folder in Caches (the background session's `com.apple.nsurlsessiond`) that the
    /// sandbox will not let go is kept with a note; an app folder that cannot go still fails the step.
    @Test(arguments: [true, false]) func onlySystemFoldersMayStay(system: Bool) throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        let manager = FileManager.default
        let caches = directory.appendingPathComponent("Caches")
        let locked = caches.appendingPathComponent(system ? "com.apple.nsurlsessiond/Downloads" : "route-tiles/0")
        try manager.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data([1]).write(to: locked.appendingPathComponent("part"))
        try Data([1]).write(to: caches.appendingPathComponent("other.bin"))
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? manager.removeItem(at: directory)
        }

        if system {
            let kept = try ResetTrackex.eraseFiles(owned: [], emptied: [caches], manager: manager)
            #expect(kept.count == 1 && kept[0].hasPrefix("kept Caches/com.apple.nsurlsessiond NSCocoaErrorDomain 513"))
        } else {
            #expect(throws: ResetFileFailure.self) { try ResetTrackex.eraseFiles(owned: [], emptied: [caches], manager: manager) }
        }
        #expect(!manager.fileExists(atPath: caches.appendingPathComponent("other.bin").path))
    }

    /// On the simulator and on a phone where Health was never authorised, disabling background delivery
    /// fails; the reset's import step still finishes.
    @Test func cancelImportsFinishesWithoutHealthAuthorisation() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ResetLog(url: directory.appendingPathComponent("reset-log.txt"))
        let reset = ResetTrackex.live(model: nil, marker: ResetMarker(url: directory.appendingPathComponent("reset.json")),
                                      request: WatchErase(), log: log)
        do {
            try await HealthKitRouteSource().stopBackgroundDelivery()
            print("reset-diagnosis: Health disable ok")
        } catch {
            print("reset-diagnosis: Health disable failed \(ResetLog.code(error))")
        }
        _ = try await reset.runStep(.cancelImports)
        print("reset-diagnosis: log \(log.text)")
    }
}
