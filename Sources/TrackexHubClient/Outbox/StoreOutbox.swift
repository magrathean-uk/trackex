import Foundation
import Synchronization
import TrackexCore
import TrackexStore

/// Why a flush starts. New points respect the backoff; a relaunch or a background URLSession wake
/// is a fresh chance the system granted, so it clears the backoff first.
public enum OutboxFlushTrigger: Sendable, Hashable {
    case newPoints
    case relaunch
    case backgroundSession
}

/// Points in a flush where a test can stop the outbox as if the process died (see `CrashSafety`).
enum OutboxStep: Sendable, Hashable {
    /// A batch operation was formed and committed; nothing was sent.
    case batchFormed(Int64)
    /// The operation is marked in flight; its points are not yet read and nothing was sent.
    case inFlight(Int64)
    /// The hub replied with success; the store is not yet updated.
    case replied(Int64)
}

/// Exponential backoff after the hub was unreachable or failed: `initial`, doubled per failure, at
/// most `maximum`.
public struct OutboxBackoff: Sendable, Hashable {
    public var initial: TimeInterval
    public var maximum: TimeInterval

    public init(initial: TimeInterval = 5, maximum: TimeInterval = 600) {
        self.initial = initial
        self.maximum = maximum
    }

    func delay(afterFailures failures: Int) -> TimeInterval {
        let exponent = Double(min(max(failures - 1, 0), 30))
        return min(maximum, initial * pow(2, exponent))
    }
}

/// The `Outbox` over the phone store and `HubAPI` (interface 8, docs/api/swift-seams.md).
///
/// One FIFO of `batch` and `delete` operations in the store. A pass sends the oldest operation that
/// is neither acknowledged nor quarantined; when there is none it forms the next batch (at most
/// `Contract.maxOverlandFeatures` pending points, one transaction) and sends that. A batch's points
/// leave pending state only after `HubAPI.ingest` returned (exactly `{"result":"ok"}`); a batch a
/// deletion left without points is acknowledged locally without an upload. `HubError.rejected`
/// quarantines the operation with its points; any other failure stops the flush and backs off, so a
/// later operation never overtakes an earlier one. An operation still in flight after a relaunch is
/// sent again; ingest and deletion are idempotent on the hub.
///
/// With a `BackgroundBatchUploader`, batches go through a background URLSession instead of
/// `HubAPI.ingest`: the pass hands the head batch over and stops; the batch stays in flight while
/// its task runs (also across a suspension or relaunch) and is acknowledged, quarantined or backed
/// off when the task completes, after which the flush continues. Deletions still go through `HubAPI`.
public actor StoreOutbox: Outbox {
    private let diagnostics: TransferDiagnostics
    private let store: PhoneStore
    private let hub: any HubAPI
    private let deviceID: String
    private let backoff: OutboxBackoff
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let fault: (@Sendable (OutboxStep) async throws -> Void)?
    private let uploader: BackgroundBatchUploader?
    private let signals = ChangeSignals()
    private var attached = false

    private var running: Task<Void, Never>?
    private var rerun = false
    private var failures = 0
    private var retryAt: Date?
    private var retryTask: Task<Void, Never>?

    /// - Parameters:
    ///   - deviceID: the app install's stable identifier (`AppEnvironment.installID`), part of the
    ///     hub's idempotency key.
    ///   - sleep: waits before the automatic retry after a failure; the default is `Task.sleep`.
    ///   - uploader: sends batches through a background URLSession; nil sends them through `hub`.
    public init(
        store: PhoneStore, hub: any HubAPI, deviceID: String, backoff: OutboxBackoff = OutboxBackoff(),
        uploader: BackgroundBatchUploader? = nil, diagnostics: (any DiagnosticsLog)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.init(store: store, hub: hub, deviceID: deviceID, backoff: backoff, now: now, sleep: sleep, fault: nil,
                  uploader: uploader, diagnostics: diagnostics)
    }

    init(
        store: PhoneStore, hub: any HubAPI, deviceID: String, backoff: OutboxBackoff,
        now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
        fault: (@Sendable (OutboxStep) async throws -> Void)?, uploader: BackgroundBatchUploader? = nil,
        diagnostics: (any DiagnosticsLog)? = nil
    ) {
        self.diagnostics = TransferDiagnostics(log: diagnostics)
        self.uploader = uploader
        self.store = store
        self.hub = hub
        self.deviceID = deviceID
        self.backoff = backoff
        self.now = now
        self.sleep = sleep
        self.fault = fault
    }

    // MARK: Outbox
    /// Sends in order until the queue is empty or a send fails. While backing off after a failure it
    /// returns at once; the automatic retry or a relaunch or background wake sends later.
    public func flush() async {
        await flush(trigger: .newPoints)
    }

    public func flush(trigger: OutboxFlushTrigger) async {
        let pending = try? await store.outboxStatus()
        diagnostics.record("flush_requested", fields: [
            "trigger": .string(String(describing: trigger)),
            "pending_points": .int(pending?.pendingPoints ?? 0),
            "backoff_remaining": .double(max(0, retryAt?.timeIntervalSince(now()) ?? 0))
        ])
        await attachUploader()
        if trigger != .newPoints { clearBackoff() }
        if let running {
            rerun = true
            await running.value
            return
        }
        if let retryAt, now() < retryAt { return }
        let task = Task { await self.drain() }
        running = task
        await task.value
    }

    /// The app's `handleEventsForBackgroundURLSession`: reconnects to the uploader's session, settles
    /// the batches whose uploads finished, calls `completionHandler` once the session delivered its
    /// events and flushes. False, without calling the handler, when `identifier` is not the
    /// uploader's session.
    public func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) async
        -> Bool {
        guard let uploader, uploader.identifier == identifier else { return false }
        uploader.holdSystemCompletion(completionHandler)
        await flush(trigger: .backgroundSession)
        return true
    }

    public func status() async throws -> OutboxStatus {
        try await store.outboxStatus()
    }

    public nonisolated func statusUpdates() -> AsyncStream<OutboxStatus> {
        let ticks = signals.subscribe()
        let store = store
        return AsyncStream { continuation in
            let task = Task {
                var last: OutboxStatus?
                for await _ in ticks {
                    guard let current = try? await store.outboxStatus(), current != last else { continue }
                    last = current
                    continuation.yield(current)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A tick now and after every change of the store's outbox state.
    nonisolated func changes() -> AsyncStream<Void> {
        signals.subscribe()
    }

    /// Tells subscribers that the store changed outside a flush (a local deletion, new points).
    nonisolated func storeChanged() {
        signals.send()
    }

    /// When the next automatic retry may run; nil when not backing off.
    var nextRetry: Date? { retryAt }

    // MARK: Flush
    private func drain() async {
        repeat {
            rerun = false
            if await !pass() { break }
        } while rerun
        running = nil
    }

    /// Sends operations until the queue is empty (true) or a send failed (false).
    private func pass() async -> Bool {
        do {
            while true {
                try Task.checkCancellation()
                if let head = try await store.operations().first(where: { $0.state != .quarantined }) {
                    try await send(head)
                } else if let formed = try await store.formBatch() {
                    signals.send()
                    let count = try await store.batchPoints(formed.id).count
                    diagnostics.record("batch_formed", operation: formed.id, fields: ["point_count": .int(count)])
                    try await step(.batchFormed(formed.id))
                } else {
                    succeeded()
                    return true
                }
            }
        } catch is CancellationError {
            return false
        } catch is OutboxAbort {
            return false
        } catch is OutboxWaiting {
            return false
        } catch {
            failed()
            return false
        }
    }

    private func send(_ operation: OutboxOperation) async throws {
        if operation.state == .queued {
            do {
                try await store.markInFlight(operation.id)
            } catch StoreError.operationNotAvailable {
                return // A deletion pruned it after it was read; the next round reads the queue again.
            }
            signals.send()
        }
        try await step(.inFlight(operation.id))
        do {
            switch operation.kind {
            case .batch:
                // A running upload already holds the batch's points in its body file, even when a
                // deletion has since emptied the batch: it must land before anything behind it is sent.
                if let uploader, await uploader.isUploading(operation.id) {
                    throw OutboxWaiting()
                }
                let points = try await store.batchPoints(operation.id)
                if points.isEmpty {
                    try await store.acknowledgeEmptyBatch(operation.id)
                    diagnostics.record("acknowledged", operation: operation.id)
                } else if let uploader {
                    try await uploader.upload(operation.id, points: points, deviceID: deviceID)
                    throw OutboxWaiting()
                } else {
                    try await foregroundUpload(operation.id, points: points)
                    try await step(.replied(operation.id))
                    try await store.acknowledgeBatch(operation.id)
                    diagnostics.record("acknowledged", operation: operation.id)
                }
            case .delete(let target):
                let deleted: Int
                switch target {
                case .day(let day): deleted = try await hub.deleteDay(day)
                case .area(let circle): deleted = try await hub.deleteArea(circle)
                }
                try await step(.replied(operation.id))
                try await store.acknowledgeDelete(operation.id, hubDeleted: deleted)
                diagnostics.record("acknowledged", operation: operation.id)
            }
        } catch HubError.rejected(_, let code, _) {
            // Every 4xx quarantines: the hub never retries a refused request unchanged (hub-v1.md).
            try await store.quarantine(operation.id, errorCode: code)
            diagnostics.record("quarantined", operation: operation.id)
        }
        signals.send()
    }

    private func step(_ step: OutboxStep) async throws {
        do {
            try await fault?(step)
        } catch {
            throw OutboxAbort()
        }
    }

    // MARK: Background uploads
    private func attachUploader() async {
        guard let uploader, !attached else { return }
        attached = true
        await uploader.attach { [weak self] operation, outcome in
            await self?.finishBackgroundUpload(operation, outcome)
        }
    }

    /// Settles a batch whose background upload task completed, then continues the flush. A
    /// completion for a batch no longer in flight (a duplicate upload after a relaunch) changes
    /// nothing.
    func finishBackgroundUpload(_ operation: Int64, _ outcome: BackgroundUploadOutcome) async {
        if let running { await running.value }
        do {
            guard try await store.operation(operation)?.state == .inFlight else { return }
            switch outcome {
            case .acknowledged:
                try await step(.replied(operation))
                try await store.acknowledgeBatch(operation)
                diagnostics.record("acknowledged", operation: operation)
            case .rejected(let code):
                try await store.quarantine(operation, errorCode: code)
                diagnostics.record("quarantined", operation: operation)
            case .failed:
                failed()
                return
            }
        } catch is OutboxAbort {
            return
        } catch {
            failed()
            return
        }
        signals.send()
        await flush(trigger: .backgroundSession)
    }

    // MARK: Backoff
    private func succeeded() {
        clearBackoff()
    }

    private func clearBackoff() {
        failures = 0
        retryAt = nil
        retryTask?.cancel()
        retryTask = nil
    }

    private func failed() {
        failures += 1
        let delay = backoff.delay(afterFailures: failures)
        var fields = diagnostics.failure()
        fields["seconds"] = .double(delay)
        diagnostics.record("backoff_scheduled", fields: fields)
        retryAt = now().addingTimeInterval(delay)
        retryTask?.cancel()
        let sleep = sleep
        retryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.retryDue()
        }
    }

    /// The automatic retry waited its delay on the continuous clock; a wall clock that stepped back
    /// meanwhile must not make it return early, so it drops `retryAt` before flushing.
    private func retryDue() async {
        retryAt = nil
        await flush()
    }
}

extension StoreOutbox {
    private func foregroundUpload(_ operation: Int64, points: [Point]) async throws {
        let start = ContinuousClock.now
        diagnostics.record("upload_task_created", operation: operation, fields: ["session": .string("foreground")])
        do {
            try await hub.ingest(points, deviceID: deviceID)
            diagnostics.record("task_completed", operation: operation, fields: [
                "http_status": .int(200), "duration": .double(start.duration(to: .now).timeInterval)
            ])
        } catch {
            var fields = diagnostics.failure(error)
            fields["duration"] = .double(start.duration(to: .now).timeInterval)
            switch error {
            case HubError.rejected(let status, _, _), HubError.server(let status, _):
                fields["http_status"] = .int(status)
            default: break
            }
            diagnostics.record("task_completed", operation: operation, fields: fields)
            throw error
        }
    }

}

/// Thrown by the test fault hook: the outbox stops as if the process died, writing nothing more.
struct OutboxAbort: Error {}

/// The head batch is with the background uploader: the pass stops without backing off, and its
/// completion continues the flush.
struct OutboxWaiting: Error {}

/// Fan-out of change ticks. Each subscriber gets one tick at once and then one per change; a burst
/// of changes may merge into one tick.
final class ChangeSignals: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    func subscribe() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
        }
        continuation.yield()
        return stream
    }

    func send() {
        for continuation in continuations.withLock({ Array($0.values) }) {
            continuation.yield()
        }
    }
}
