import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The high-water mark (#88) and points without a day left in a queue by an earlier build. Synthetic points only.
@Suite struct WatchQueueGenerationTests {
    private struct StoredBatch: Codable {
        var seq: Int
        var points: [Point]
    }

    private struct StoredMain: Codable {
        var installID: UUID
        var lastSeq: Int
        var pending: [Point]
        var unacknowledged: [StoredBatch] = []
    }

    /// Why a point has no day: its local date, or its instant, lies outside years 1 to 9999.
    enum Undated: CaseIterable {
        case localDate, instantAfter, instantBefore

        func point(breakBefore: Bool = true) -> Point {
            var point = watchPoint(0)
            point.breakBefore = breakBefore
            switch self {
            case .localDate:
                point.timestamp = Date(timeIntervalSince1970: 253_402_300_799)
                point.utcOffsetMinutes = 60
            case .instantAfter: point.timestamp = Date(timeIntervalSince1970: 253_402_304_400)
            case .instantBefore: point.timestamp = Date(timeIntervalSince1970: -62_135_600_400)
            }
            return point
        }
    }

    @Test func theMarkFollowsTheCounterAndAnOrdinaryRestartKeepsTheInstall() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        let install = await queue.installID
        #expect(try persistence.loadHighWater() == nil)
        for second in 0..<3 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        #expect(try persistence.loadHighWater() == 3)
        let writes = persistence.highWaterWrites
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.installID == install)
        #expect(await reopened.lastSeq == 3)
        #expect(try await reopened.acknowledge(WatchAck(installID: install, ackedSeq: 3)) == 3)
        #expect(persistence.highWaterWrites == writes)
    }

    /// A queue from an earlier build has no mark, and an earlier build that ran again leaves it behind.
    @Test(arguments: [nil, 1] as [Int?])
    func aMissingOrOldMarkIsBroughtUpAtOpening(mark: Int?) async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<3 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        persistence.setHighWater(mark)
        persistence.failHighWaterSaves(true)
        #expect(throws: ScriptedFailure.self) { _ = try WatchBatchQueue(persistence: persistence) }
        persistence.failHighWaterSaves(false)
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(try persistence.loadHighWater() == 3)
        #expect(await reopened.unacknowledgedSeqs == [1, 2, 3])
    }

    @Test func theMarkAndTheCopiesAreFilesBesideTheQueue() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-mark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let main = folder.appendingPathComponent("sync.json")
        let persistence = FileWatchSyncPersistence(url: main)
        let queue = try WatchBatchQueue(persistence: persistence)
        let older = try Data(contentsOf: main)
        try await queue.append([watchPoint(0)])
        try await queue.seal()
        #expect(try persistence.loadHighWater() == 1)

        try older.write(to: main)
        let restored = try WatchBatchQueue(persistence: persistence)
        #expect(await restored.unacknowledgedSeqs == [1])
        try await restored.append([watchPoint(10)])
        #expect(try await restored.seal().map(\.seq) == [2])

        try persistence.saveBatch(
            try JSONEncoder().encode(StoredBatch(seq: 1, points: [Undated.localDate.point(), watchPoint(1)])), seq: 1)
        let bytes = try #require(try persistence.loadBatches()[1])
        let cleaned = try WatchBatchQueue(persistence: persistence)
        #expect(cleaned.openingRepairs == [.batchSetAside(seq: 1)])
        let copies = try FileManager.default.contentsOfDirectory(at: persistence.batchDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.hasPrefix("left-out") }.map { try Data(contentsOf: $0) }
        #expect(copies == [bytes])

        try Data("x".utf8).write(to: main.appendingPathExtension("highwater"))
        #expect(try persistence.loadHighWater() == nil, "not a number counts as no mark")
    }

    /// An old queue: a point without a day inside batch 2, batch 3 nothing but one, and one among the pending points.
    private func old(_ undated: Undated) throws -> MemoryPersistence {
        let persistence = MemoryPersistence()
        persistence.setMain(try JSONEncoder().encode(StoredMain(
            installID: UUID(uuidString: "00000000-0000-0000-0000-000000000088")!, lastSeq: 4,
            pending: [undated.point(), watchPoint(40), watchPoint(41)])))
        let batches = [
            [watchPoint(0)], [watchPoint(10), undated.point(), watchPoint(12)], [undated.point()], [watchPoint(30)]
        ]
        for (index, points) in batches.enumerated() {
            persistence.setBatch(try JSONEncoder().encode(StoredBatch(seq: index + 1, points: points)), seq: index + 1)
        }
        return persistence
    }

    private func everything(_ queue: WatchBatchQueue) async throws -> [WatchBatch] {
        try await queue.seal()
        return await queue.batchesToSend(outstanding: [])
    }

    /// Before, no batch holding such a point could be encoded, so the phone waited for it for ever; a time past year
    /// 9999 made the whole value unreadable, with its good points.
    @Test(arguments: Undated.allCases)
    func aPointWithoutADayIsLeftOutAndItsNeighboursAndBreakStay(undated: Undated) async throws {
        let persistence = try old(undated)
        let queue = try WatchBatchQueue(persistence: persistence)
        #expect(queue.openingRepairs == [.mainSetAside, .batchSetAside(seq: 3), .batchSetAside(seq: 2)])
        #expect(persistence.keptAside.count == 3)
        #expect(try WatchBatchQueue(persistence: persistence).openingRepairs.isEmpty)
        let batches = try await everything(queue)
        #expect(batches.map(\.seq) == [1, 2, 4, 5])
        for batch in batches { _ = try WatchPayloadCodec.encode(batch) }
        let points = batches.flatMap(\.points)
        #expect(points.map(\.timestamp) == [0, 10, 12, 30, 40, 41].map { watchPoint($0).timestamp })
        #expect(points.map(\.breakBefore) == [false, false, true, true, true, false])
    }

    @Test(arguments: Undated.allCases)
    func leavingPointsOutCanBeInterruptedAtAnyWrite(undated: Undated) async throws {
        let clean = try await everything(WatchBatchQueue(persistence: old(undated)))
        var stop = 0
        while true {
            let persistence = try old(undated)
            persistence.failWrites(after: stop)
            let opened = (try? WatchBatchQueue(persistence: persistence)) != nil
            persistence.failWrites(after: nil)
            let batches = try await everything(WatchBatchQueue(persistence: persistence))
            #expect(batches == clean, "stopped after \(stop) writes")
            if opened { break }
            stop += 1
        }
        #expect(stop > 5)
    }

    @Test func thePhoneReceivesEveryGoodPointOfAnOldQueueOnce() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        _ = try await h.seal([watchPoint(0)])
        h.watchStorage.setBatch(
            try JSONEncoder().encode(StoredBatch(seq: 1, points: [watchPoint(0), Undated.localDate.point()])), seq: 1)
        try h.restartWatch()
        _ = try await h.seal([watchPoint(10)])
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        let stored = try await h.pending()
        #expect(stored.map(\.timestamp) == [0, 10].map { watchPoint($0).timestamp })
        #expect(stored.map(\.breakBefore) == [false, true])
    }

    @Test func anAppendedOrHeldPointWithoutADayNeverEntersTheQueue() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0), Undated.localDate.point()])
        try await queue.append([watchPoint(1)])
        #expect(try await queue.seal().flatMap(\.points).map(\.breakBefore) == [false, true])

        try await queue.append([], filterState: ZoneFilterState(held: Undated.localDate.point()))
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openedFilterState?.held == nil)
        try await reopened.append([watchPoint(2)])
        #expect(try await reopened.seal().flatMap(\.points).map(\.breakBefore) == [true])
    }
}
