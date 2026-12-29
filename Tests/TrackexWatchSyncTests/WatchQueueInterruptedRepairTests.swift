import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The app ends while the queue replaces a main value that cannot be decoded. The points that waited in it are lost,
/// and however far the repair got, the next opening still knows that. Synthetic points only.
@Suite struct WatchQueueInterruptedRepairTests {
    /// Every batch was acknowledged, so only the main value says that points were waiting. The repair writes twice: it
    /// moves the damaged value, then saves the new one.
    @Test(arguments: 0...2)
    func noLineIsDrawnOverTheLostPointsWhereverTheRepairWasCutOff(writesBeforeExit: Int) async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let install = await h.watch.installID
        try await h.watch.append([watchPoint(10)])
        h.watchStorage.setMain(Data([1]))
        h.watchStorage.failWrites(after: writesBeforeExit)
        try? h.restartWatch()
        h.watchStorage.failWrites(after: nil)
        try h.restartWatch()
        #expect(h.watchStorage.setAsideCount == 1, "the damaged value is kept once")
        #expect(h.watch.openingRepairs == (writesBeforeExit < 2 ? [.mainSetAside] : []))
        #expect(await h.watch.installID != install)
        #expect(await h.watch.floor == 1, "the new install counts on from the old one")

        // The break waits through another restart, and only the next point takes it.
        try h.restartWatch()
        try await h.transfer(try await h.seal([watchPoint(20)]))
        try h.restartWatch()
        try await h.resendUnacknowledged()
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        try await h.deliverLatestContext()
        try await h.transfer(try await h.seal([watchPoint(30)]))
        try await h.deliverLatestContext()
        let stored = try await h.pending()
        #expect(stored.map(\.timestamp) == [0, 20, 30].map { watchPoint($0).timestamp })
        #expect(stored.map(\.breakBefore) == [false, true, false])
        #expect(await h.watch.unacknowledgedPointCount == 0)
    }

    /// The same on files, with an exit between the two writes of an earlier version of the app.
    @Test func aDamagedFileMovedByAnInterruptedRepairIsNotAFirstLaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let persistence = FileWatchSyncPersistence(url: folder.appendingPathComponent("sync.json"))
        #expect(try !persistence.hasSetAsideMain(), "there is no folder yet")
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0)])
        #expect(try !persistence.hasSetAsideMain())
        try persistence.setAsideMain()

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openingRepairs == [.mainSetAside])
        try await reopened.append([watchPoint(10), watchPoint(20)])
        #expect(try await reopened.seal().flatMap(\.points).map(\.breakBefore) == [true, false])
        // Repaired: the value kept aside says nothing to a later opening.
        #expect(try WatchBatchQueue(persistence: persistence).openingRepairs.isEmpty)
    }

    /// A batch set aside, or another file beside the queue's, is no sign of a lost main value.
    @Test func aFirstLaunchOwesNoBreak() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("tracker.json.unreadable-1"))
        let queue = try WatchBatchQueue(persistence: FileWatchSyncPersistence(url: folder.appendingPathComponent("sync.json")))
        #expect(queue.openingRepairs.isEmpty)
        try await queue.append([watchPoint(0)])
        #expect(try await queue.seal().first?.points.first?.breakBefore == false)
    }
}
