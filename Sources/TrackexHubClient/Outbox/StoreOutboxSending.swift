import Foundation
import TrackexCore

// In-process sending first, the hand-over to the background session, and the unreachable-hub record.
extension StoreOutbox {
    /// Sends the batch through `HubAPI.ingest` inside `runWithBackgroundTime` and acknowledges it. When that
    /// time runs out first (`BackgroundTimeExpiry`: the app is about to be suspended) and there is a
    /// background session, the request is cancelled and the batch is handed to that session before the
    /// time is given back; it stays in flight and the task's completion settles it. A request that reached
    /// the hub before the cancellation lands again from the task, which ingest's idempotency absorbs.
    func sendInProcess(_ operation: Int64) async throws {
        let uploader = uploader
        try await runWithBackgroundTime { [self] in
            let expiry = BackgroundTimeExpiry.current
            if let uploader, expiry?.hasExpired == true {
                return try await handOver(operation, to: uploader, reason: "suspension")
            }
            guard let upload = try await submitInProcess(operation) else {
                try await store.acknowledgeEmptyBatch(operation)
                diagnostics.record("acknowledged", operation: operation)
                return
            }
            expiry?.onExpiry { upload.cancel() }
            let sentGaps: [WatchPrivacyGap]
            do {
                sentGaps = try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
            } catch is CancellationError where expiry?.hasExpired == true {
                guard let uploader else { throw CancellationError() }
                do {
                    return try await handOver(operation, to: uploader, reason: "suspension")
                } catch is OutboxWaiting {
                    throw OutboxWaiting()
                } catch {
                    throw CancellationError()
                }
            }
            try await acknowledgeLegacyInput(operation, watchPrivacyGaps: sentGaps)
        }
    }

    /// Creates the in-process request task with the batch's points as they stand, in the same store transaction as the
    /// zone recheck and the handoff mark (`PhoneStore.withCurrentBatch`): only after the background time is granted, so
    /// a zone saved while the grant was awaited still withdraws its fix (round 4 blocker 1). Nil when nothing is left.
    func submitInProcess(_ operation: Int64) throws -> Task<[WatchPrivacyGap], any Error>? {
        let deviceID = deviceID
        return try store.withCurrentBatchAndWatchGaps(operation) { current, gaps in
            guard !current.isEmpty else { return nil }
            let identity = UploadIdentity(install: deviceID)
            return Task {
                try await self.foregroundUpload(operation, points: current, identity: identity, watchPrivacyGaps: gaps)
                return gaps
            }
        }
    }

    /// Waits for this process's settling of the handoff marks, starting it when none has succeeded or is running.
    /// Callers that come together share one attempt. When it fails, the first of them gets the error and the others
    /// `OutboxWaiting`, so that one failure backs off once; the next caller starts another. Until one succeeds nothing is
    /// handed off.
    func settledHandoffs() async throws {
        guard !stopped else { throw CancellationError() }
        let settlement = handoffSettlement ?? Task { try await self.settleHandoffs() }
        handoffSettlement = settlement
        do {
            try await settlement.value
        } catch {
            guard handoffSettlement == settlement else { throw OutboxWaiting() }
            handoffSettlement = nil
            throw error
        }
    }

    /// Once per process: an in-flight batch is handed off only while a background task holds it. Throws when the store
    /// cannot say which batches are in flight, which is not the same as none.
    private func settleHandoffs() async throws {
        var live: Set<Int64> = []
        if let uploader {
            for operation in try await store.operations() where operation.state == .inFlight {
                if await uploader.isUploading(operation.id) { live.insert(operation.id) }
            }
        }
        // A stopped uploader knows of no task any more, so its answers no longer count.
        try Task.checkCancellation()
        try await store.settleHandoffs(live: live)
        try await reconcileCancellations()
    }

    /// Whether a request that ended with `error` may still land on the hub (#91): false when the hub answered it, or
    /// when nothing was sent (no pairing, the pin did not match).
    static func mayLand(after error: any Error) -> Bool {
        switch error {
        case HubError.rejected, HubError.server, HubError.unauthorized, HubError.malformedReply, HubError.pinMismatch,
             HubError.notPaired:
            false
        default:
            true
        }
    }

    func acknowledgeSent(
        _ operation: Int64, watchPrivacyGaps: [WatchPrivacyGap], cancellingUpload: Bool = false
    ) async throws {
        try await step(.replied(operation))
        try await store.acknowledgeBatch(operation, watchPrivacyGaps: watchPrivacyGaps, cancellingUpload: cancellingUpload)
        diagnostics.record("acknowledged", operation: operation)
    }

    func acknowledgeLegacyInput(
        _ operation: Int64, watchPrivacyGaps: [WatchPrivacyGap], cancellingUpload: Bool = false
    ) async throws {
        guard try await !requiresManagedInput(operation) else {
            throw HubError.server(status: 503, code: "history_unavailable")
        }
        try await acknowledgeSent(operation, watchPrivacyGaps: watchPrivacyGaps, cancellingUpload: cancellingUpload)
    }

    /// Starts the batch's background upload task and throws `OutboxWaiting`: the batch stays in flight until
    /// the task completes (also across a suspension or relaunch). The points are read again after the last
    /// suspension, under the store's write queue, and the task is created on it once the handoff mark is committed:
    /// a point an undo or deletion removed meanwhile is never submitted, and a batch it emptied is retired instead
    /// (DEC-060), which returns normally. Each point goes out under its own device_id (DEC-054, DEC-059).
    func handOver(_ operation: Int64, to uploader: BackgroundBatchUploader, reason: String) async throws {
        let prepared = try await uploader.prepare(operation)
        let deviceID = deviceID
        let started = try store.withCurrentBatchAndWatchGaps(operation) { current, gaps -> Bool in
            guard !current.isEmpty else { return false }
            guard gaps.isEmpty else { throw HubError.server(status: 503, code: "watch_privacy_gap_foreground_required") }
            let identity = UploadIdentity(install: deviceID)
            do {
                try uploader.start(prepared, operation: operation, points: current, identity: identity)
            } catch let error as HubError {
                // A body the client itself refuses to encode is a refusal of the batch.
                if case .rejected = error { refusedSubmissions.insert(operation) }
                throw error
            }
            return true
        }
        guard started else {
            try await store.acknowledgeEmptyBatch(operation)
            diagnostics.record("acknowledged", operation: operation)
            return
        }
        diagnostics.record("handed_over", operation: operation, fields: ["reason": .string(reason)])
        scheduleStaleCheck(in: Self.staleUploadAge)
        throw OutboxWaiting()
    }

    /// Since when every send has failed with `HubError.unreachable` (no connection to the hub at all); nil
    /// once a send reached the hub, whatever it answered. Kept in memory: a relaunch starts counting again.
    /// The status stream ticks when it is set or cleared.
    public func hubUnreachableSince() -> Date? { unreachableSince }

    /// Records how a send ended: nil when the hub answered with success, else its error. Only an
    /// unreachable hub keeps (or starts) the unreachable period; any other `HubError` means the hub answered
    /// or a pairing problem the app shows on its own, so it ends it. Other errors (the store's, a
    /// cancellation) say nothing about the hub.
    func noteReach(_ error: (any Error)?) {
        let before = unreachableSince
        switch error {
        // This phone's own hold on a background handover: the hub was not asked.
        case HubError.server(_, "watch_privacy_gap_foreground_required")?: return
        case nil: unreachableSince = nil
        case HubError.unreachable?: unreachableSince = unreachableSince ?? now()
        case is HubError: unreachableSince = nil
        default: return
        }
        if (before == nil) != (unreachableSince == nil) { signals.send() }
    }
}

/// When the app says it cannot reach the hub: points are waiting and every send has failed as unreachable
/// for `delay` or more (the pilot's walks with the VPN down failed this way for 30 minutes and more).
public enum HubReachNotice {
    public static let delay: TimeInterval = 600

    public static func shows(unreachableSince: Date?, pendingPoints: Int, now: Date) -> Bool {
        guard let unreachableSince, pendingPoints > 0 else { return false }
        return now.timeIntervalSince(unreachableSince) >= delay
    }

    /// When the notice first shows, for a screen that has to look again then; nil when no failure is running.
    public static func showsAt(unreachableSince: Date?) -> Date? {
        unreachableSince?.addingTimeInterval(delay)
    }
}
