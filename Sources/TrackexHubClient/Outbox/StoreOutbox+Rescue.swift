import Foundation
import TrackexStore

// A batch whose in-process rescue was refused while its background task was still out.
extension StoreOutbox {
    /// The original task's own report decides, since the hub may have accepted that upload. A task that ended
    /// with no reply is not proof in this process (`lostAfterRefusal`, which does not outlive it). A session can
    /// stop listing a finished task before it delivers the completion, so while the task's body file, emptied
    /// here, shows that none has been settled, the refusal waits out one window stored with the batch: a relaunch neither skips nor
    /// restarts it, and a check ends the wait when no completion ever comes. After that, or with no body left,
    /// the kept code (the hub's refusal of this body) applies.
    ///
    /// No URLSession signal says that a completion will never come, so one delivered after the window finds the
    /// refusal applied.
    func settleKeptRefusal(_ operation: Int64, uploader: BackgroundBatchUploader) async throws {
        if await uploader.isUploading(operation) { throw OutboxWaiting() }
        uploader.emptyBodies(operation)
        if uploader.awaitsCompletion(operation), let end = try await store.awaitUnreportedUpload(operation) {
            scheduleStaleCheck(in: end.timeIntervalSince(now()))
            throw OutboxWaiting()
        }
        // Everything read before a suspension is read again: a completion may have settled the batch meanwhile.
        let current = try await store.operation(operation)
        try Task.checkCancellation()
        guard let current, current.state == .inFlight, let code = current.errorCode else { return }
        if lostAfterRefusal.contains(operation) || uploader.isCompleting(operation) { throw OutboxWaiting() }
        try await refused(operation, code: code, submitted: true)
        uploader.removeBodies(operation)
    }
}
