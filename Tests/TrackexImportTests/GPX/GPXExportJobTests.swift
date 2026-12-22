import Foundation
import Testing
import TrackexCore
@testable import TrackexImport

/// A maker stub that parks until released; `waitUntilHeld` returns only once it is parked, so a release
/// can never run before the hold exists.
private actor Hold {
    private var held: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private(set) var made = 0

    func park() async {
        made += 1
        await withCheckedContinuation { continuation in
            held = continuation
            entered?.resume()
            entered = nil
        }
    }

    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { entered = $0 }
    }

    func release() { held?.resume(); held = nil }
}

@MainActor private final class Allowed { var value = true }

@MainActor @Suite struct GPXExportJobTests {
    private let day = LocalDay(year: 2026, month: 3, day: 14)!

    /// The maker parks until released and then gives bytes; the job writes the file only when it publishes.
    private func rig() throws -> (job: GPXExportJob, hold: Hold) {
        let hold = Hold()
        let job = GPXExportJob(maker: { _, _, _, _ in
            await hold.park()
            return Data("x".utf8)
        })
        return (job, hold)
    }

    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    @Test func aFinishedFileIsSharedWhileTheScreenIsStillThere() async throws {
        let (job, hold) = try rig()
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        await hold.waitUntilHeld()
        await hold.release()
        await job.finished()
        let file = try #require(job.file)
        #expect(exists(file.url))
        job.close()
        #expect(!exists(file.url) && job.file == nil)
    }

    @Test func aFileFinishedAfterTheScreenWentAwayIsDeletedAtOnce() async throws {
        let (job, hold) = try rig()
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        await hold.waitUntilHeld()
        job.cancel()
        #expect(await hold.made == 1)
        await hold.release()
        await job.finished()
        #expect(job.file == nil && !job.busy && !job.failed)
    }

    @Test func aFileFinishedAfterADeletionStartedIsDeleted() async throws {
        let (job, hold) = try rig()
        let allowed = Allowed()
        job.start(day: day, points: [], clipCircles: [], allowed: { allowed.value })
        await hold.waitUntilHeld()
        allowed.value = false
        await hold.release()
        await job.finished()
        #expect(job.file == nil && !job.failed)
    }

    @Test func cancelClosesAnOpenShareSheetAndFreesTheJobForANewExport() async throws {
        let (job, hold) = try rig()
        job.start(day: day, points: [], clipCircles: [], allowed: { true })
        await hold.waitUntilHeld()
        await hold.release()
        await job.finished()
        let file = try #require(job.file)
        job.cancel()
        #expect(job.file == nil && !exists(file.url))
        #expect(!job.busy)
    }

    /// A file handed in by URL is removed alone: its folder may hold other things.
    @Test func removingAFileMadeFromAnyURLLeavesItsFolderAndNeighbours() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-tempfile-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mine = folder.appendingPathComponent("mine.gpx"), other = folder.appendingPathComponent("other.txt")
        try Data("x".utf8).write(to: mine)
        try Data("y".utf8).write(to: other)
        GPXTempFile(url: mine).remove()
        #expect(!FileManager.default.fileExists(atPath: mine.path))
        #expect(FileManager.default.fileExists(atPath: other.path), "the neighbour in the same folder is untouched")
    }

    @Test func aLaunchDeletesOnlyTheExportFoldersLeftBehind() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-leftovers-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let left = try GPXExporter.writeFile(Data("x".utf8), named: "day.gpx", in: base)
        let other = base.appendingPathComponent("other.txt")
        try Data("y".utf8).write(to: other)
        GPXTempFile.removeLeftovers(in: base)
        #expect(!FileManager.default.fileExists(atPath: left.deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func aFileMadeByWriteTakesItsOwnFolderWithIt() throws {
        let file = try #require(GPXTempFile.write(Data("x".utf8), day: day))
        let folder = file.url.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: file.url.path))
        file.remove()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
