import Foundation
import Synchronization
import Testing
@testable import Trackex

/// Setting a damaged history aside when the process ends part of the way.
@Suite @MainActor struct StoreSetAsideTests {
    private struct Ended: Error {}

    private let names = ["trackex.sqlite", "trackex.sqlite-journal", "trackex.sqlite-shm", "trackex.sqlite-wal"]
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let aside = "damaged-20270115T080000Z"

    /// Ends the work right after the given move.
    private final class Files: FileManager, @unchecked Sendable {
        var movesLeft: Int
        let intent: URL

        init(movesLeft: Int, intent: URL) {
            self.movesLeft = movesLeft
            self.intent = intent
            super.init()
        }

        override func moveItem(at source: URL, to destination: URL) throws {
            #expect(fileExists(atPath: intent.path), "the destination is saved before any file moves")
            try super.moveItem(at: source, to: destination)
            movesLeft -= 1
            if movesLeft == 0 { throw Ended() }
        }
    }

    /// Made-up bytes in the history's four files and in one that has nothing to do with it.
    private func history() throws -> URL {
        let folder = try LaunchMigrationTests.temporaryDirectory()
        for name in names + ["engine-state.json"] {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        return folder
    }

    private func expectOneCompleteSet(in folder: URL) throws {
        let manager = FileManager.default
        #expect(try manager.contentsOfDirectory(atPath: folder.path).sorted() == [aside, "engine-state.json"])
        let kept = folder.appendingPathComponent(aside)
        #expect(try manager.contentsOfDirectory(atPath: kept.path).sorted() == names)
        for name in names {
            #expect(try Data(contentsOf: kept.appendingPathComponent(name)) == Data(name.utf8))
        }
        #expect(try Data(contentsOf: folder.appendingPathComponent("engine-state.json")) == Data("engine-state.json".utf8))
    }

    @Test(arguments: 1...4) func theNextLaunchFinishesTheMoveBeforeItOpens(moves: Int) async throws {
        let folder = try history()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = Files(movesLeft: moves, intent: folder.appendingPathComponent(DamagedHistory.intentName))
        #expect(throws: Ended.self) { try DamagedHistory.setAside(in: folder, now: now, manager: files) }

        let foundAtOpen = Mutex<[String]?>(nil)
        let launcher = ShellLauncher(
            openStore: { _ in
                let found = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                foundAtOpen.withLock { $0 = found }
                throw Ended()
            },
            assemble: { _ in throw Ended() }, openWatch: StoreOpenWatch(folder: folder))
        launcher.build()
        await launcher.opening?.value

        let found = foundAtOpen.withLock { $0 }?.filter { $0 != "store-open-errors.txt" }
        #expect(found == [aside, "engine-state.json"], "the open sees no part of the old history")
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("store-open-errors.txt"))
        try expectOneCompleteSet(in: folder)
    }

    @Test(arguments: 1...4) func askingAgainLaterUsesTheSameFolder(moves: Int) throws {
        let folder = try history()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = Files(movesLeft: moves, intent: folder.appendingPathComponent(DamagedHistory.intentName))
        #expect(throws: Ended.self) { try DamagedHistory.setAside(in: folder, now: now, manager: files) }
        try DamagedHistory.setAside(in: folder, now: now.addingTimeInterval(3600))
        try expectOneCompleteSet(in: folder)
    }

    @Test func aHistoryStartedAfterACompleteMoveStays() throws {
        let folder = try history()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = Files(movesLeft: 4, intent: folder.appendingPathComponent(DamagedHistory.intentName))
        #expect(throws: Ended.self) { try DamagedHistory.setAside(in: folder, now: now, manager: files) }
        try Data([7]).write(to: DamagedHistory.file(in: folder))
        try DamagedHistory.resume(in: folder)
        #expect(try Data(contentsOf: DamagedHistory.file(in: folder)) == Data([7]))
        try FileManager.default.removeItem(at: DamagedHistory.file(in: folder))
        try expectOneCompleteSet(in: folder)
    }

    @Test func aMoveThatCannotFinishOpensNothingAndKeepsTheWaysOut() async throws {
        let folder = try history()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = Files(movesLeft: 1, intent: folder.appendingPathComponent(DamagedHistory.intentName))
        #expect(throws: Ended.self) { try DamagedHistory.setAside(in: folder, now: now, manager: files) }
        // The journal is back beside the database, so the move finds its place taken.
        try Data([7]).write(to: folder.appendingPathComponent("trackex.sqlite-journal"))

        let opens = Mutex(0)
        let launcher = ShellLauncher(
            openStore: { _ in
                opens.withLock { $0 += 1 }
                throw Ended()
            },
            assemble: { _ in throw Ended() }, openWatch: StoreOpenWatch(folder: folder))
        launcher.build()
        await launcher.opening?.value

        #expect(opens.withLock { $0 } == 0)
        #expect(launcher.openFailure?.isDamaged == true)
        #expect(FileManager.default.fileExists(atPath: DamagedHistory.file(in: folder).path))
    }

    @Test func nothingMovesWhenTheDestinationCannotBeSaved() throws {
        let folder = try history()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A folder where the intent is first written makes that write fail.
        let written = folder.appendingPathComponent(DamagedHistory.intentName + ".new")
        try FileManager.default.createDirectory(at: written, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try DamagedHistory.setAside(in: folder, now: now) }
        for name in names {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
        }
    }
}
