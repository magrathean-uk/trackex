import Foundation
import TrackexCore
import TrackexStore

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
            do {
                try await withTaskCancellationHandler { try await upload.value } onCancel: { upload.cancel() }
            } catch is CancellationError where expiry?.hasExpired == true {
                guard let uploader else { throw CancellationError() }
                return try await handOver(operation, to: uploader, reason: "suspension")
            }
            try await acknowledgeSent(operation)
        }
    }

    /// Creates the in-process request task with the batch's points as they stand, in the same store transaction as the
    /// zone recheck and the handoff mark (`PhoneStore.withCurrentBatch`): only after the background time is granted, so
    /// a zone saved while the grant was awaited still withdraws its fix (round 4 blocker 1). Nil when nothing is left.
    func submitInProcess(_ operation: Int64) throws -> Task<Void, any Error>? {
        let deviceID = deviceID
        return try store.withCurrentBatch(operation) { current in
            guard !current.points.isEmpty else { return nil }
            let identity = UploadIdentity(install: deviceID, watchInstalls: current.watchInstalls)
            return Task { try await self.foregroundUpload(operation, points: current.points, identity: identity) }
        }
    }

    /// Waits for this process's settling of the handoff marks, starting it the first time.
    func settledHandoffs() async {
        if handoffSettlement == nil { handoffSettlement = Task { await self.settleHandoffs() } }
        await handoffSettlement?.value
    }

    /// Once per process: an in-flight batch is handed off only while a background task holds it.
    func settleHandoffs() async {
        var live: Set<Int64> = []
        if let uploader, let operations = try? await store.operations() {
            for operation in operations where operation.state == .inFlight {
                if await uploader.isUploading(operation.id) { live.insert(operation.id) }
            }
        }
        try? await store.settleHandoffs(live: live)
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

    func acknowledgeSent(_ operation: Int64) async throws {
        try await step(.replied(operation))
        try await confirmSameHub(releasing: operation)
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

/// The hub the queue belongs to (#210, #219, #220; `PhoneStore.bindQueue(to:)`).
extension StoreOutbox {
    /// Whether the queue may go to the hub paired now: true while unpaired (every send then fails as not paired), or
    /// when the queue is that hub's or takes it now; false while it waits for the owner's choice. The pairing is read
    /// before the store transaction, never inside it.
    func queueGoesToPairedHub() async throws -> Bool {
        guard case .paired(let credential) = await hub.pairingState() else { return true }
        return try await store.bindQueue(to: credential.tlsPin) == .ready
    }

    /// Before a reply settles anything: a reply that came while the pairing moved to another hub settles nothing, and
    /// the operation waits with the queue. `releasing` names a batch whose transport has finished with that reply, so
    /// no transport holds it any more and a zone written meanwhile still withdraws its fixes.
    func confirmSameHub(releasing batch: Int64? = nil) async throws {
        guard try await queueGoesToPairedHub() else {
            if let batch { try? await store.releaseHandoff(batch, mayLand: false) }
            throw OutboxWaiting()
        }
    }

    /// Work queued for a hub paired earlier, waiting for the owner's choice; nil when there is none.
    public func previousHubWork() async -> PreviousHubWork? {
        try? await store.previousHubWork()
    }

    /// The owner's choice for work queued for a hub paired earlier: `send` moves the waiting points to the hub paired
    /// now, otherwise they leave the queue. That hub's queued deletes are dropped either way. Then the queue flushes.
    public func resolvePreviousHub(send: Bool) async throws {
        try await store.resolvePreviousHub(send: send)
        diagnostics.record("previous_hub_resolved", fields: ["send": .bool(send)])
        signals.send()
        await flush(trigger: .relaunch)
    }
}
