import Foundation
import TrackexCore

// In-process sending first, the hand-over to the background session, and the unreachable-hub record.
extension StoreOutbox {
    /// Sends the batch through `HubAPI.ingest` inside `runWithBackgroundTime` and acknowledges it. When that
    /// time runs out first (`BackgroundTimeExpiry`: the app is about to be suspended) and there is a
    /// background session, the request is cancelled and the batch is handed to that session before the
    /// time is given back; it stays in flight and the task's completion settles it. A request that reached
    /// the hub before the cancellation lands again from the task, which ingest's idempotency absorbs.
    func sendInProcess(_ operation: Int64, points: [Point], identity: UploadIdentity) async throws {
        let uploader = uploader
        try await runWithBackgroundTime { [self] in
            let expiry = BackgroundTimeExpiry.current
            if let uploader, expiry?.hasExpired == true {
                return try await handOver(operation, to: uploader, reason: "suspension")
            }
            let upload = Task { try await self.foregroundUpload(operation, points: points, identity: identity) }
            expiry?.onExpiry { upload.cancel() }
            do {
                try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
            } catch is CancellationError where expiry?.hasExpired == true {
                guard let uploader else { throw CancellationError() }
                return try await handOver(operation, to: uploader, reason: "suspension")
            }
            try await acknowledgeSent(operation)
        }
    }

    func acknowledgeSent(_ operation: Int64) async throws {
        try await step(.replied(operation))
        try await store.acknowledgeBatch(operation)
        diagnostics.record("acknowledged", operation: operation)
    }

    /// Starts the batch's background upload task and throws `OutboxWaiting`: the batch stays in flight until
    /// the task completes (also across a suspension or relaunch). The points are read again after the last
    /// suspension, under the store's write lock, and the task is created inside it: a point an undo or
    /// deletion removed meanwhile is never submitted, and a batch it emptied is retired instead (DEC-060),
    /// which returns normally. Each point goes out under its own device_id (DEC-054, DEC-059).
    func handOver(_ operation: Int64, to uploader: BackgroundBatchUploader, reason: String) async throws {
        let prepared = try await uploader.prepare(operation)
        let deviceID = deviceID
        let started = try store.withCurrentBatch(operation) { current -> Bool in
            guard !current.points.isEmpty else { return false }
            let identity = UploadIdentity(install: deviceID, watchInstalls: current.watchInstalls)
            try uploader.start(prepared, operation: operation, points: current.points, identity: identity)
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
