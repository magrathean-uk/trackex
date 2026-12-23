import Foundation
import Synchronization
import TrackexCore
import TrackexStore

/// The `Outbox` over the phone store and `HubAPI` (interface 8, docs/api/swift-seams.md).
///
/// One FIFO of `batch` and `delete` operations in the store (a delete by day, by area or of an undone
/// import's keys). A pass sends the oldest operation that
/// is neither acknowledged nor quarantined; when there is none it forms the next batch (at most
/// `Contract.maxOverlandFeatures` pending points, one transaction) and sends that. A batch's points
/// leave pending state only after `HubAPI.ingest` returned (exactly `{"result":"ok"}`); a batch a
/// deletion left without points is acknowledged locally without an upload. A permanent
/// `HubError.rejected` of a batch of several points splits it in halves that keep its place in the
/// FIFO (`PhoneStore.maxSplitsPerBatch` bounds that) and quarantines a refused single point, delete or
/// unsplittable batch with the hub's code; `sendQuarantinedAgain` moves quarantined batches back once.
/// 408, 425 and 429 and any other failure stops the flush and backs off, so a later operation never
/// overtakes an earlier one. An operation still in flight after a relaunch is
/// sent again; ingest and deletion are idempotent on the hub.
///
/// Batches go through `HubAPI.ingest` in process whenever `sendsInProcess` says the process can run
/// (the app is in front, or a location session keeps it running), each inside `runWithBackgroundTime`.
/// The build 14 pilot showed the background URLSession holding almost every task until a rescue sent it
/// in process in about 0.5 s, so it is kept for what only it can do. With a `BackgroundBatchUploader`
/// a batch is handed to the background session instead when the process cannot send it: the granted time
/// runs out mid-send (`BackgroundTimeExpiry`: the request is cancelled and the batch handed over before the
/// time is given back), or `sendsInProcess` is false (the system launched the app for its session, or it
/// is about to be suspended). A handed-over batch stays in flight while its task runs (also across a
/// suspension or relaunch) and is acknowledged, quarantined or backed off when the task completes, after
/// which the flush continues. Deletions always go through `HubAPI`.
/// A flush that finds the head batch with a task sends the exact body that task submitted, when that
/// file can be read and decoded, once through `HubAPI.ingest` (inside `runWithBackgroundTime`),
/// acknowledges it and only then cancels the task: at once while `sendsInProcess` holds, else once the
/// task is older than `staleUploadAge`. A refused rescue keeps the batch, and every
/// operation behind it, waiting until that task reports with a reply, since the task may still land;
/// a task that ends with no reply leaves them waiting until a relaunch finds it gone. A rescue that
/// cannot run or fails for now leaves the batch with its task; one more attempt follows no sooner than
/// `staleUploadAge` later.
/// While the process runs, a check is scheduled for that age, so the rescue does not wait for a later
/// flush. A 2xx the uploader cannot prove came over a connection pinned to the current
/// pairing is sent once through `HubAPI.ingest` in the same way and acknowledged on its success; the
/// third refusal-class reply without that proof for one batch counts as a refusal.
public actor StoreOutbox: Outbox {
    let diagnostics: TransferDiagnostics
    let store: PhoneStore
    let hub: any HubAPI
    let deviceID: String
    let backoff: OutboxBackoff
    let now: @Sendable () -> Date
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let fault: (@Sendable (OutboxStep) async throws -> Void)?
    let uploader: BackgroundBatchUploader?
    let runWithBackgroundTime: OutboxBackgroundTime
    let signals = ChangeSignals()
    let deadlineSleep: @Sendable (TimeInterval) async throws -> Void
    /// True while nothing may be sent (sample data, item 12G): every flush, background wake and "Send again"
    /// returns at once without touching the queue, the uploader or the hub.
    let paused: @Sendable () -> Bool
    /// True while the process can send a batch itself (the app is in front, or a location session keeps it
    /// running); false sends through the background session (the app is about to be suspended, or the
    /// system launched it for that session's events). Asked once per batch.
    let sendsInProcess: @Sendable () async -> Bool
    /// Completions being settled, chained per batch so each settles after the one before it.
    var settlements: [Int64: Task<Void, Never>] = [:]
    /// When each batch's last in-process rescue was tried, so a failed one is not repeated sooner
    /// than `staleUploadAge` later.
    var rescueAttempts: [Int64: Date] = [:]
    /// Batches whose in-process rescue was refused and whose task then ended with no reply: they wait
    /// for a relaunch (a new outbox), since the hub may still finish that request.
    var lostAfterRefusal: Set<Int64> = []
    /// The coalesced in-process check for a background task reaching `staleUploadAge`.
    var staleCheckAt: Date?
    var staleCheck: Task<Void, Never>?

    /// How long a background upload task may wait, while the process cannot send itself, before a flush
    /// sends its batch in process anyway. The 19 Nov walk showed the system holding tasks on cellular for 2 minutes while the app ran, yet
    /// the same body sent in process took 0.5 s; Wi-Fi tasks took 9 to 58 s, so 30 s keeps most of them. A rescue
    /// that races a task that was about to land is harmless: ingest is idempotent and the batch is
    /// acknowledged once, then the task cancelled.
    static let staleUploadAge: TimeInterval = 30
    /// The one attachment of the uploader: its session inventory and sweep of unused bodies. Every flush waits for it.
    var attachment: Task<Void, Never>?
    var stopped = false
    /// This process's one settling of which in-flight batches a transport still holds (`settleHandoffs`); every pass
    /// and background completion waits for it before handing anything off.
    var handoffSettlement: Task<Void, Never>?

    var running: Task<Void, Never>?
    var rerun = false
    /// A relaunch or background-session flush joined a running pass: after it, even a failed one, the queue
    /// is tried again at once (R1-ALERTS: the open after WireGuard came back was swallowed).
    var rerunClearsBackoff = false
    var failures = 0
    /// Since when every send has failed as unreachable; nil once one reached the hub (`noteReach`).
    var unreachableSince: Date?
    var retryAt: Date?
    var retryTask: Task<Void, Never>?
    /// Which timer is current; UInt64, never Int (arm64_32 watch). A timer that wakes after a newer one replaced it does nothing.
    private var retryGeneration: UInt64 = 0

    /// - Parameters:
    ///   - deviceID: the app install's stable identifier (`AppEnvironment.installID`), part of the
    ///     hub's idempotency key.
    ///   - sleep: waits before the automatic retry after a failure; the default is `Task.sleep`.
    ///   - uploader: sends batches through a background URLSession; nil sends them through `hub`.
    ///   - runWithBackgroundTime: wraps the in-process send of a batch whose background task went
    ///     stale, so a suspension mid-request is less likely; the default simply runs it.
    ///   - paused: read at every flush; while true nothing is sent (sample data).
    ///   - sendsInProcess: whether the process can send a batch itself now (see the property).
    public init(
        store: PhoneStore, hub: any HubAPI, deviceID: String, backoff: OutboxBackoff = OutboxBackoff(),
        uploader: BackgroundBatchUploader? = nil, diagnostics: (any DiagnosticsLog)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        runWithBackgroundTime: @escaping OutboxBackgroundTime = { body in try await body() },
        paused: @escaping @Sendable () -> Bool = { false },
        sendsInProcess: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.init(store: store, hub: hub, deviceID: deviceID, backoff: backoff, now: now, sleep: sleep, fault: nil,
                  uploader: uploader, diagnostics: diagnostics, runWithBackgroundTime: runWithBackgroundTime,
                  paused: paused, sendsInProcess: sendsInProcess)
    }

    init(
        store: PhoneStore, hub: any HubAPI, deviceID: String, backoff: OutboxBackoff,
        now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
        fault: (@Sendable (OutboxStep) async throws -> Void)?, uploader: BackgroundBatchUploader? = nil,
        diagnostics: (any DiagnosticsLog)? = nil,
        runWithBackgroundTime: @escaping OutboxBackgroundTime = { body in try await body() },
        deadlineSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        paused: @escaping @Sendable () -> Bool = { false },
        sendsInProcess: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.deadlineSleep = deadlineSleep
        self.paused = paused
        self.sendsInProcess = sendsInProcess
        self.diagnostics = TransferDiagnostics(log: diagnostics)
        self.uploader = uploader
        self.runWithBackgroundTime = runWithBackgroundTime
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
        guard !stopped else { return }
        guard !paused() else {
            diagnostics.record("flush_paused", fields: ["trigger": .string(String(describing: trigger))])
            return
        }
        let pending = try? await store.outboxStatus()
        diagnostics.record("flush_requested", fields: [
            "trigger": .string(String(describing: trigger)),
            "pending_points": .int(pending?.pendingPoints ?? 0),
            "backoff_remaining": .double(max(0, retryAt?.timeIntervalSince(now()) ?? 0))
        ])
        await attachUploader()
        guard !stopped else { return }
        if trigger.clearsBackoff { clearBackoff() }
        if let running {
            rerun = true
            if trigger.clearsBackoff { rerunClearsBackoff = true }
            await running.value
            return
        }
        if let retryAt, now() < retryAt {
            // Nothing is sent while backing off, but what was committed meanwhile (an import) changes the counts shown.
            signals.send()
            return
        }
        let task = Task { await self.drain() }
        running = task
        await task.value
    }

    public func status() async throws -> OutboxStatus {
        try await Self.status(of: store)
    }

    // MARK: Flush
    private func drain() async {
        await settledHandoffs()
        repeat {
            rerun = false
            if await !pass(), !takeRerunAfterFailure() { break }
        } while rerun
        rerunClearsBackoff = false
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
            noteReach(error)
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
                try await sendBatch(operation)
            case .delete(let target):
                try await sendDelete(operation.id, target: target)
            case .undoImport:
                try await sendImportUndo(operation.id)
            }
        } catch HubError.rejected(let status, let code, _) where !OutboxBackoff.retryableStatuses.contains(status) {
            // A 4xx is a permanent refusal: the hub never retries a refused request unchanged (hub-v1.md).
            // 408, 425 and 429 only mean "not now", so they fall through to the backoff instead.
            try await refused(operation.id, code: code)
        }
        signals.send()
    }

    private func sendBatch(_ operation: OutboxOperation) async throws {
        if try await requiresManagedInput(operation.id) {
            if let uploader, await uploader.isUploading(operation.id) { throw OutboxWaiting() }
            try await sendManagedInput(operation.id)
            return
        }
        // A refused rescue waits for the original task's own report; once a later process finds that
        // task gone, the refusal stands. A task that ended with no reply is not proof in this process.
        if let uploader, operation.state == .inFlight, let code = operation.errorCode {
            if lostAfterRefusal.contains(operation.id) { throw OutboxWaiting() }
            if await uploader.isUploading(operation.id) { throw OutboxWaiting() }
            try await refused(operation.id, code: code)
            return
        }
        // A running upload already holds the batch's points in its body file, even when a
        // deletion has since emptied the batch: it lands, or its exact body is sent in its
        // place once it is stale, before anything behind it is sent.
        if let uploader, await uploader.isUploading(operation.id) {
            try await sendStaleUpload(operation.id, uploader: uploader)
            return
        }
        // Either path reads the points only where it creates its transport's task (`PhoneStore.withCurrentBatch`).
        if let uploader, !(await sendsInProcess()) {
            // An emptied batch is retired without asking the uploader, which needs a pairing to prepare.
            if try await store.batchPoints(operation.id).isEmpty {
                try await store.acknowledgeEmptyBatch(operation.id)
                diagnostics.record("acknowledged", operation: operation.id)
                return
            }
            try await handOver(operation.id, to: uploader, reason: "not_running")
            return
        }
        do {
            try await sendInProcess(operation.id)
        } catch is OutboxWaiting {
            throw OutboxWaiting()  // handed to a background task, which holds the points now
        } catch {
            try? await store.releaseHandoff(operation.id, mayLand: Self.mayLand(after: error))
            throw error
        }
    }

    /// A permanent refusal of an operation, from every send path (foreground, background completion,
    /// unverified resend, stale rescue). A batch of several points is split in halves, so the good
    /// points are sent and only the refused ones stay held (`PhoneStore.splitRefusedBatch` bounds the
    /// splitting); a batch a deletion has emptied meanwhile is retired, since the hub accepted none of
    /// it and nothing is left to hold; anything else is quarantined with the hub's code.
    func refused(_ operation: Int64, code: String) async throws {
        if try await store.splitRefusedBatch(operation) {
            diagnostics.record("batch_split", operation: operation)
        } else if case .batch? = try await store.operation(operation)?.kind,
                  try await store.batchPoints(operation).isEmpty {
            try await store.acknowledgeEmptyBatch(operation)
            diagnostics.record("acknowledged", operation: operation)
        } else {
            try await store.quarantine(operation, errorCode: code)
            diagnostics.record("quarantined", operation: operation)
        }
    }

    func step(_ step: OutboxStep) async throws {
        do {
            try await fault?(step)
        } catch {
            throw OutboxAbort()
        }
    }

    // MARK: Backoff
    private func succeeded() {
        clearBackoff()
    }

    func clearBackoff() {
        failures = 0
        retryAt = nil
        retryGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
    }

    func failed() {
        guard !stopped else { return }
        failures += 1
        let delay = backoff.delay(afterFailures: failures)
        var fields = diagnostics.failure()
        fields["seconds"] = .double(delay)
        diagnostics.record("backoff_scheduled", fields: fields)
        retryAt = now().addingTimeInterval(delay)
        retryTask?.cancel()
        retryGeneration &+= 1
        let generation = retryGeneration
        let sleep = sleep
        retryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.retryDue(generation)
        }
    }

    /// The automatic retry waited its delay on the continuous clock; a wall clock that stepped back
    /// meanwhile must not make it return early, so it drops `retryAt` before flushing.
    /// A timer that finished sleeping after it was replaced or cleared must not drop the new deadline.
    private func retryDue(_ generation: UInt64) async {
        guard generation == retryGeneration else { return }
        retryAt = nil
        await flush()
    }
}

extension StoreOutbox {
    public nonisolated func statusUpdates() -> AsyncStream<OutboxStatus> {
        let ticks = signals.subscribe()
        let store = store
        return AsyncStream { continuation in
            let task = Task {
                var last: OutboxStatus?
                for await _ in ticks {
                    guard let current = try? await Self.status(of: store), current != last else { continue }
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
}
