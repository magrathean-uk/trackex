import Foundation
import TrackexCore
import TrackexStore

// Refusals and the backoff after a failure.
extension StoreOutbox {
    /// A permanent refusal of an operation, from every send path (foreground, background completion,
    /// unverified resend, stale rescue). A batch of several points is split in halves, so the good
    /// points are sent and only the refused ones stay held (`PhoneStore.splitRefusedBatch` bounds the
    /// splitting); a batch a deletion has emptied meanwhile is retired, since the hub accepted none of
    /// it and nothing is left to hold; anything else is quarantined with the hub's code.
    ///
    /// A batch is split or held only when the hub refused its submitted body: `submitted` for a background task's
    /// reply or a kept refusal, else the mark `foregroundUpload` set. A refused status or receipt read says nothing
    /// about the points, so it throws and the pass backs off.
    func refused(_ operation: Int64, code: String, submitted: Bool = false) async throws {
        let marked = refusedSubmissions.remove(operation) != nil
        if !submitted, !marked, case .batch? = try await store.operation(operation)?.kind {
            throw HubError.server(status: 503, code: code)
        }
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

    /// Counts in the store the refusals without pin proof it is owed, and refuses the batch at the last one; true when
    /// it did. A count the store cannot write stays owed (in memory) and the batch is not sent again until it is in.
    func countOwedRefusals(_ operation: Int64) async throws -> Bool {
        var count = 0
        while let owed = owedRefusals[operation] {
            guard try await store.operation(operation)?.state == .inFlight else {
                owedRefusals[operation] = nil
                return false
            }
            count = try await store.countUnverifiedRefusal(operation)
            owedRefusals[operation] = owed > 1 ? owed - 1 : nil
        }
        guard count >= Self.maxUnverifiedRefusals else { return false }
        try await refused(operation, code: Self.unverifiedRefusalCode, submitted: true)
        return true
    }

    // MARK: Backoff
    func succeeded() {
        clearBackoff()
    }

    func clearBackoff() {
        failures = 0
        retryAt = nil
        retryGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
    }

    /// Backs off unless a backoff was scheduled since `mark` was read from `backoffs`: a flush and a completion that
    /// met on one failure count it once.
    func failed(unlessSince mark: UInt64) {
        guard backoffs == mark else { return }
        failed()
    }

    func failed() {
        guard !stopped else { return }
        failures += 1
        backoffs &+= 1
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
