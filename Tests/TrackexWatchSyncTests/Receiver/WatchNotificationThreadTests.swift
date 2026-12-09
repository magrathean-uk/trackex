import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Review 9 Dec, core F1: Settings and the Watch screen write SwiftUI state in their `onReceive` closures, which
/// run on the posting thread. Both watch-sync notifications are therefore posted on the main thread, whichever
/// thread the WatchConnectivity delegate or the receiver actor calls from.
@Suite(.serialized) struct WatchNotificationThreadTests {
    /// Other suites post the same name from their own stores, so the checks are "at least one, none off the main
    /// thread".
    /// Waits for `count` deliveries of `name` and returns whether each ran on the main thread.
    private func deliveries(
        of name: Notification.Name, object: AnyObject? = nil, count: Int = 1, trigger: () async throws -> Void
    ) async throws -> [Bool] {
        let seen = Mutex<[Bool]>([])
        let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
            let onMain = Thread.isMainThread
            seen.withLock { $0.append(onMain) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await trigger()
        for _ in 0..<200 where seen.withLock({ $0.count }) < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        return seen.withLock { $0 }
    }

    private func store() throws -> ReceivedWatchContextStore {
        let defaults = try #require(UserDefaults(suiteName: "watch-notification-thread-\(UUID().uuidString)"))
        return ReceivedWatchContextStore(defaults: defaults)
    }

    @Test func savingAContextOffTheMainThreadNotifiesOnTheMainThread() async throws {
        let store = try store()
        let context = WatchContext(installID: UUID(), state: .full, lastSeq: 1)
        let received = ReceivedWatchContext(context, receivedAt: Date(), reportedAt: Date())
        let threads = try await deliveries(of: ReceivedWatchContextStore.didChange) {
            await Task.detached { store.save(received) }.value
        }
        #expect(!threads.isEmpty && !threads.contains(false))
    }

    @Test func noteInboundOffTheMainThreadNotifiesOnTheMainThread() async throws {
        let store = try store()
        let context = WatchContext(installID: UUID(), state: .full, lastSeq: 1)
        let heard = Date(timeIntervalSince1970: 1_781_604_000)
        store.save(ReceivedWatchContext(context, receivedAt: heard, reportedAt: heard))
        // The setup save's own notification is queued on the main thread; let it go before observing.
        await MainActor.run {}
        let threads = try await deliveries(of: ReceivedWatchContextStore.didChange) {
            await Task.detached { store.noteInbound(at: heard.addingTimeInterval(3_600)) }.value
        }
        #expect(!threads.isEmpty && !threads.contains(false))
    }

    @Test func aReceivedBatchSignalsItsAcknowledgementOnTheMainThread() async throws {
        let zone = ZoneCircle(centre: Coordinate(latitude: 50.0, longitude: 10.2), radiusMetres: 500)
        let h = try await ReceiverHarness(zones: [zone])
        try await h.launchPhone()
        let batch = try await h.seal(watchTrack(0..<5))
        let receiver = h.phone.receiver
        let threads = try await deliveries(of: PhoneWatchReceiver.didAcknowledge, object: receiver) {
            _ = try await h.transfer(batch)
        }
        #expect(threads == [true])
    }
}
