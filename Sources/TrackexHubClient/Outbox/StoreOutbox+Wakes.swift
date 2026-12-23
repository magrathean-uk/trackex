import Foundation
import TrackexCore
import TrackexStore

/// The outbox's entries besides `flush`: the system's background-session wake and "Send again". Both do
/// nothing while the outbox is paused (sample data).
extension StoreOutbox {
    /// Cancels this outbox's work and waits for operations already in progress to return.
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        running?.cancel()
        settlements.values.forEach { $0.cancel() }
        handoffSettlement?.cancel()
        clearBackoff()
        staleCheck?.cancel()
        await uploader?.stop()
        await running?.value
        await handoffSettlement?.value
        for settlement in settlements.values { await settlement.value }
    }

    /// The app's `handleEventsForBackgroundURLSession`: reconnects to the uploader's session, settles
    /// the batches whose uploads finished, calls `completionHandler` once the session delivered its
    /// events and flushes. False, without calling the handler, when `identifier` is not the
    /// uploader's session.
    public func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async
        -> Bool {
        guard let uploader, uploader.identifier == identifier else { return false }
        guard !stopped, !paused() else {
            completionHandler()
            return true
        }
        uploader.holdSystemCompletion(completionHandler)
        await flush(trigger: .backgroundSession)
        return true
    }

    /// "Send again": moves every quarantined batch back to the queue once, as a new operation in its
    /// old place, queues refused import undos again, and flushes. Quarantined day and area deletes stay held with
    /// their reason. The flush keeps an active backoff (the scheduled retry sends then); otherwise a drain starts
    /// or the running one reads the queue again. A batch the hub refuses again is split or quarantined again with
    /// its new code. Returns how many batches and undos moved.
    @discardableResult
    public func sendQuarantinedAgain() async throws -> Int {
        guard !stopped, !paused() else { return 0 }
        let moved = try await store.requeueQuarantined()
        // A fully held batch moves nothing but can have its reason rewritten, so the status is always refreshed.
        signals.send()
        guard moved > 0 else { return 0 }
        await flush(trigger: .sendAgain)
        return moved
    }
}
