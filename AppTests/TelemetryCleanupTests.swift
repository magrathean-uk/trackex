import Foundation
import MagratheanStats
import Testing
@testable import Trackex

/// What a launch and a reset clean up of the crash and usage data.
@Suite @MainActor struct TelemetryCleanupTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Counts the removals and fails as many as it is told to.
    private final class Files: FileManager, @unchecked Sendable {
        var removals = 0
        var failures = 0

        override func removeItem(at url: URL) throws {
            removals += 1
            if failures > 0 {
                failures -= 1
                throw CocoaError(.fileWriteNoPermission)
            }
            try super.removeItem(at: url)
        }
    }

    // MARK: The retired crash folder

    @Test func thePresentFolderIsRemovedAtTheFirstLaunchAlone() throws {
        let support = try folder(), files = Files(), defaults = freshDefaults()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = support.appendingPathComponent(RetiredCrashStore.folder)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data([1]).write(to: old.appendingPathComponent("payload.json"))
        for _ in 0..<3 { RetiredCrashStore.remove(from: support, defaults: defaults, manager: files) }
        #expect(files.removals == 1)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: support.path), "nothing beside it goes")
    }

    @Test func anAbsentFolderIsLookedForOnce() throws {
        let support = try folder(), files = Files(), defaults = freshDefaults()
        defer { try? FileManager.default.removeItem(at: support) }
        for _ in 0..<3 { RetiredCrashStore.remove(from: support, defaults: defaults, manager: files) }
        #expect(files.removals == 1)
        #expect(defaults.bool(forKey: RetiredCrashStore.removedKey))
    }

    @Test func aFailedRemovalIsTriedAgainAtTheNextLaunch() throws {
        let support = try folder(), files = Files(), defaults = freshDefaults()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = support.appendingPathComponent(RetiredCrashStore.folder)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        files.failures = 1
        RetiredCrashStore.remove(from: support, defaults: defaults, manager: files)
        #expect(FileManager.default.fileExists(atPath: old.path) && !defaults.bool(forKey: RetiredCrashStore.removedKey))
        for _ in 0..<2 { RetiredCrashStore.remove(from: support, defaults: defaults, manager: files) }
        #expect(files.removals == 2)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    // MARK: The setup count and a reset

    private func usage(in directory: URL) -> UsageReporter {
        UsageReporter(
            configuration: .init(app: "trackex", appName: "Trackex", websiteID: "test", appVersion: "1.0", directory: directory),
            send: { _ in throw URLError(.notConnectedToInternet) }, pause: { _ in })
    }

    /// The saved days answer only after the reset has stopped the counts and erased their folder.
    @Test func aSetupCountHeldAcrossAResetDoesNotBringTheFolderBack() async throws {
        let directory = try folder()
        let usage = usage(in: directory), setup = SetupCount()
        let (asked, ask) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (answered, answer) = AsyncStream<Void>.makeStream()
        var written = 0
        setup.record(
            days: {
                ask.finish()
                for await _ in gate {}
                answer.finish()
                return 12
            },
            write: { days in
                written += 1
                usage.daily("setup", TrackexTelemetry.setupData(gpxImport: false, watchPaired: nil, hubPaired: false, days: days))
            })
        for await _ in asked {}

        setup.stop()
        await usage.finishWriting()
        try FileManager.default.removeItem(at: directory)
        open.finish()
        for await _ in answered {}
        for _ in 0..<50 { await Task.yield() }
        await usage.finishWriting()
        #expect(written == 0)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func aReturnDuringAResetLeavesNoSetupOwedAndTheErasedFolderGone() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let counts = directory.appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: counts, withIntermediateDirectories: true)
        let (gate, open) = AsyncStream<Void>.makeStream()
        var counted = 0
        let damaged = NSError(domain: "GRDB.DatabaseError", code: 26)
        let launcher = ShellLauncher(
            openStore: { _ in throw damaged }, assemble: { _ in throw damaged },
            marker: ResetMarker(url: directory.appendingPathComponent("reset.json")),
            makeReset: { _, marker, request in
                ResetTrackex(marker: marker, request: request) { step in
                    if step == .eraseFiles {
                        try FileManager.default.removeItem(at: counts)
                        for await _ in gate {}
                    }
                    return step == .eraseWatch ? .noWatch : nil
                }
            },
            countActivation: { counted += 1 })

        // An activation before the store is open owes a setup count.
        launcher.sceneBecameActive()
        await launcher.opening?.value
        #expect(launcher.owesSetup && counted == 1)

        launcher.resetTrackex()
        #expect(!launcher.owesSetup, "it was about the data being erased")
        launcher.sceneBecameActive()
        #expect(!launcher.owesSetup && counted == 1)
        open.finish()
        #expect(await LaunchMigrationTests.eventually { launcher.reset == nil })
        await launcher.opening?.value
        #expect(!launcher.owesSetup && counted == 1)
        #expect(!FileManager.default.fileExists(atPath: counts.path))
    }

    /// The next installation counts again.
    @Test func aSetupCountAfterAResetIsWritten() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let usage = usage(in: directory), setup = SetupCount()
        setup.stop()
        try FileManager.default.removeItem(at: directory)
        let (done, finish) = AsyncStream<Int?>.makeStream()
        setup.record(days: { 3 }, write: { days in
            usage.daily("setup", TrackexTelemetry.setupData(gpxImport: false, watchPaired: nil, hubPaired: false, days: days))
            finish.yield(days)
            finish.finish()
        })
        for await days in done { #expect(days == 3) }
        await usage.finishWriting()
        #expect(FileManager.default.fileExists(atPath: directory.path))
    }
}
