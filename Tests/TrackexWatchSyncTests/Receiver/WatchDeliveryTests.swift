import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// One decode per delivery (#75). The bodies here are not payloads at all, so a second read of one anywhere
/// after the delivery was made would fail instead of giving the decoder's value.
@Suite struct WatchDeliveryTests {
    private let unreadable = Data("{}".utf8)

    private final class Reads: Sendable {
        private let value = Mutex((batches: 0, contexts: 0))
        var batches: Int { value.withLock { $0.batches } }
        var contexts: Int { value.withLock { $0.contexts } }
        func batch() { value.withLock { $0.batches += 1 } }
        func context() { value.withLock { $0.contexts += 1 } }
    }

    private func countingDecoder(_ reads: Reads, batch: WatchBatch, context: WatchContext) -> WatchDelivery.Decoder {
        WatchDelivery.Decoder(
            batch: { _ in
                reads.batch()
                return batch
            },
            context: { _ in
                reads.context()
                return context
            })
    }

    @Test func admissionAndTheReceiverShareOneDecode() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        let batch = try await h.seal(watchTrack(0..<5))
        let context = WatchContext(installID: batch.installID, state: .full, lastSeq: 1)
        let reads = Reads()
        let decoder = countingDecoder(reads, batch: batch, context: context)

        let first = WatchDelivery(.batch(unreadable), decoder: decoder)
        let second = WatchDelivery(.watchContext(unreadable), decoder: decoder)
        for _ in 0..<2 {
            #expect(first.installID == batch.installID)
            #expect(first.oldestFix == batch.points.first?.timestamp)
            #expect(first.sentAt == batch.points.last?.timestamp)
            #expect(second.context == context)
        }
        h.phone.receiver.deliver(first)
        h.phone.receiver.deliver(second)
        h.phone.receiver.finishInbox()
        await h.phone.receiver.run(zones: [])

        #expect(try await h.pending() == h.expected(watchTrack(0..<5)))
        #expect(h.link.last?.ack == WatchAck(installID: batch.installID, ackedSeq: 1))
        #expect(reads.batches == 1 && reads.contexts == 1)
    }

    @Test func theFirstAndLastFixDoNotDependOnTheOrderOfThePoints() {
        let points = [3, 9, 1, 7].map { watchPoint($0) }
        let batch = WatchDelivery.Batch(WatchBatch(installID: UUID(), seq: 1, points: points))
        #expect(batch.oldestFix == watchPoint(1).timestamp)
        #expect(batch.newestFix == watchPoint(9).timestamp)
        let empty = WatchDelivery.Batch(WatchBatch(installID: UUID(), seq: 1, points: []))
        #expect(empty.oldestFix == nil && empty.newestFix == nil)
    }

    /// What admission and "last heard" see of a body that does not decode, and the line the receiver keeps.
    @Test func aMalformedPayloadCarriesNothingAndIsStillRecorded() async throws {
        let h = try await ReceiverHarness()
        let log = RecordingLog()
        let store = try PhoneStore(path: h.databasePath)
        let link = h.link
        let publisher = PhoneContextPublisher { try link.send($0, pending: 0) }
        let receiver = PhoneWatchReceiver(sink: store.pointSink, publisher: publisher, installs: h.installs, diagnostics: log)
        for inbound in [WatchInbound.batch(unreadable), .watchContext(unreadable)] {
            let delivery = WatchDelivery(inbound)
            #expect(delivery.installID == nil && delivery.oldestFix == nil)
            #expect(delivery.sentAt == nil && delivery.context == nil)
            receiver.deliver(delivery)
        }
        receiver.finishInbox()
        await receiver.run(zones: [])

        #expect(log.events.first { $0.kind == .transfer }?.fields["committed"] == .bool(false))
        let contextLine = log.events.first { $0.fields["direction"] == .string("watch_context") }
        #expect(contextLine?.fields["error"] != nil)
        #expect(try await store.pendingPoints().isEmpty)
        #expect(h.installs.load() == nil)
    }

    @Test func aSavedContextIsReplayedOnlyWhenItPassesTheEncodersCheck() {
        let good = WatchContext(installID: UUID(), state: .full, lastSeq: 4, ackedSeq: 3)
        #expect(WatchDelivery(stored: good)?.context == good)
        let impossible = WatchContext(installID: UUID(), state: .full, lastSeq: 2, ackedSeq: 3)
        #expect(WatchDelivery(stored: impossible) == nil)
    }
}
