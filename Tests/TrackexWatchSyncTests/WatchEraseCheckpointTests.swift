import Foundation
import Testing
import TrackexWatchSync

@Suite struct WatchEraseCheckpointTests {
    @Test func unreadableFileCannotBecomeANewEraseAfterRelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("watch-erase.json")
        #expect(try WatchEraseCheckpoint.load(from: file) == nil)
        let request = WatchErase()
        try WatchEraseCheckpoint(request: request).save(to: file)
        var pending = try #require(try WatchEraseCheckpoint.load(from: file))
        #expect(pending.pending == request)
        let receipt = pending.complete()
        try pending.save(to: file)
        let saved = try Data(contentsOf: file)
        let damaged = Data(saved.prefix(3))
        try damaged.write(to: file, options: .atomic)
        #expect(throws: DecodingError.self) { try WatchEraseCheckpoint.load(from: file) }
        #expect(try Data(contentsOf: file) == damaged)
        try saved.write(to: file, options: .atomic)
        let recovered = try #require(try WatchEraseCheckpoint.load(from: file))
        #expect(recovered.decision(for: request) == .reply(receipt))
    }

    @Test func aNewIDERasesAndASeenIDReturnsItsReceipt() throws {
        let first = WatchErase(requestedAt: Date(timeIntervalSince1970: 500))
        var checkpoint = WatchEraseCheckpoint(request: first)
        let firstReceipt = checkpoint.complete()
        let second = WatchErase(requestedAt: Date(timeIntervalSince1970: 400))
        #expect(checkpoint.decision(for: first) == .reply(firstReceipt))
        #expect(checkpoint.decision(for: second) == .erase)

        var updated = WatchEraseCheckpoint(request: second, after: checkpoint)
        let secondReceipt = updated.complete()
        let restored = try reload(updated)
        #expect(restored.decision(for: first) == .reply(firstReceipt))
        #expect(restored.decision(for: second) == .reply(secondReceipt))
        #expect(restored.pending == nil)
    }

    @Test func aPersistedPendingRequestResumesAndKeepsEarlierReceipts() throws {
        let previous = WatchErase()
        var checkpoint = WatchEraseCheckpoint(request: previous)
        let receipt = checkpoint.complete()
        let request = WatchErase()
        let restored = try reload(WatchEraseCheckpoint(request: request, after: checkpoint))

        #expect(restored.pending == request)
        #expect(restored.decision(for: request) == .erase)
        #expect(restored.decision(for: previous) == .reply(receipt))
    }

    @Test func aLostReplyAfterCompletionDoesNotEraseAgainAfterRelaunch() throws {
        let request = WatchErase()
        var interrupted = try reload(WatchEraseCheckpoint(request: request))
        #expect(interrupted.pending == request)
        #expect(interrupted.decision(for: request) == .erase)

        let receipt = interrupted.complete(at: Date(timeIntervalSince1970: 1234))
        // The receipt was saved, but the connection dropped before the phone received it.
        let relaunched = try reload(interrupted)
        #expect(relaunched.pending == nil)
        #expect(relaunched.decision(for: request) == .reply(receipt))
    }

    @Test func aSupersededPendingCommandStaysRetiredAfterRelaunch() throws {
        let old = WatchErase()
        let newer = WatchErase().superseding(old)
        let pending = try reload(WatchEraseCheckpoint(request: newer, after: WatchEraseCheckpoint(request: old)))
        #expect(pending.decision(for: old) == .superseded)
        #expect(pending.decision(for: newer) == .erase)
    }

    @Test(arguments: [-100.0, 100.0])
    func anUnseenSupersededCommandCannotEraseFreshWork(clockDelta: Double) throws {
        let old = WatchErase()
        let middle = WatchErase().superseding(old)
        let latest = WatchErase(requestedAt: old.requestedAt.addingTimeInterval(clockDelta)).superseding(middle)
        let command = try #require(WatchErase(userInfo: latest.userInfo))
        #expect(command == latest)
        var state = try reload(WatchEraseCheckpoint(request: command))
        #expect(state.decision(for: middle) == .superseded)
        #expect(state.decision(for: command) == .erase)
        let receipt = state.complete()
        let restored = try reload(state)
        #expect(restored.decision(for: old) == .superseded)
        #expect(restored.decision(for: command) == .reply(receipt))
        let next = try reload(WatchEraseCheckpoint(request: WatchErase(), after: restored))
        #expect(next.decision(for: old) == .superseded)
        #expect(next.decision(for: command) == .reply(receipt))
    }

    @Test func originalEnvelopeAndCheckpointStillDecode() throws {
        let request = WatchErase()
        #expect(WatchErase(userInfo: request.userInfo) == request)
        #expect(try reload(WatchEraseCheckpoint(request: request)).pending == request)
    }

    private func reload(_ checkpoint: WatchEraseCheckpoint) throws -> WatchEraseCheckpoint {
        try JSONDecoder().decode(WatchEraseCheckpoint.self, from: JSONEncoder().encode(checkpoint))
    }
}
