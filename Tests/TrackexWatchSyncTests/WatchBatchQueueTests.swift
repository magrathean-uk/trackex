import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

@Suite struct WatchBatchQueueTests {
    @Test func installIDAndSeqPersistInAFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-watchsync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = FileWatchSyncPersistence(url: directory.appendingPathComponent("sync.json"))
        let first = try WatchBatchQueue(persistence: persistence)
        let installID = await first.installID
        try await first.append((0..<1001).map { watchPoint($0) })
        let sealed = try await first.seal()
        #expect(sealed.map(\.seq) == [1, 2, 3])
        #expect(sealed.map(\.points.count) == [500, 500, 1])

        let second = try WatchBatchQueue(persistence: persistence)
        #expect(await second.installID == installID)
        #expect(await second.lastSeq == 3)
        #expect(await second.batchesToSend(outstanding: [2]).map(\.seq) == [1, 3])
        try await second.append([watchPoint(2000)])
        #expect(try await second.seal().map(\.seq) == [4])
        #expect(try await second.acknowledge(WatchAck(installID: UUID(), ackedSeq: 4)) == 0)
        #expect(try await second.acknowledge(WatchAck(installID: installID, ackedSeq: 3)) == 3)
        #expect(await second.unacknowledgedSeqs == [4])
    }

    @Test func failedSaveChangesNothing() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0)])
        persistence.setFailSaves(true)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        await #expect(throws: ScriptedFailure.self) { try await queue.append([watchPoint(10)]) }
        #expect(await queue.lastSeq == 0)
        #expect(await queue.pendingPointCount == 1)
        persistence.setFailSaves(false)
        #expect(try await queue.seal().map(\.seq) == [1])
        var phone = watchPoint(20)
        phone.source = .phone
        await #expect(throws: WatchBatchQueueError.notAWatchPoint) { try await queue.append([phone]) }
    }
}
