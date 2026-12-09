import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Review round 2 of #161: the phone says when an acknowledgement moved after a commit, also for a batch whose every
/// point a zone drops, so Upload details can refresh its watch count without waiting for the watch.
@Suite struct ReceiverAckSignalTests {
    @Test func aBatchThatStoresNoPointsStillSignalsItsAcknowledgement() async throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: 50.0, longitude: 10.2), radiusMetres: 500)
        let h = try await ReceiverHarness(zones: [zone])
        try await h.launchPhone()
        let batch = try await h.seal(watchTrack(0..<5))
        let receiver = h.phone.receiver
        let signals = Mutex(0)
        let token = NotificationCenter.default.addObserver(
            forName: PhoneWatchReceiver.didAcknowledge, object: receiver, queue: nil
        ) { _ in signals.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(token) }

        let receipt = try await h.transfer(batch)
        #expect(receipt.stored == 0 && receipt.ackedSeq == 1)
        // The signal is posted on the main thread (core F1), so it arrives just after the transfer returns.
        for _ in 0..<200 where signals.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(signals.withLock { $0 } == 1)
    }
}
