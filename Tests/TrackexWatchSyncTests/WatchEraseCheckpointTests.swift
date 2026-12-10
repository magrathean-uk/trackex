import Foundation
import Testing
import TrackexWatchSync

@Suite struct WatchEraseCheckpointTests {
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

    private func reload(_ checkpoint: WatchEraseCheckpoint) throws -> WatchEraseCheckpoint {
        try JSONDecoder().decode(WatchEraseCheckpoint.self, from: JSONEncoder().encode(checkpoint))
    }
}
