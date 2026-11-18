import Foundation
import TrackexCore

// Background uploads: settling completions, the in-process rescue of a stale task and its check.
extension StoreOutbox {
    func attachUploader() async {
        guard let uploader, !attached else { return }
        attached = true
        await uploader.attach { [weak self] operation, outcome in
            await self?.finishBackgroundUpload(operation, outcome)
        }
    }

    /// Settles a batch whose background upload task completed, then continues the flush. Completions
    /// for one batch settle one after another, each reserved before anything is awaited. A completion
    /// for a batch no longer in flight (already settled, or a duplicate upload after a relaunch)
    /// changes nothing.
    func finishBackgroundUpload(_ operation: Int64, _ outcome: BackgroundUploadOutcome) async {
        let previous = settlements[operation]
        let settlement = Task { [previous] in
            await previous?.value
            await self.settle(operation, outcome)
        }
        settlements[operation] = settlement
        await settlement.value
        if settlements[operation] == settlement { settlements[operation] = nil }
    }

    func settle(_ operation: Int64, _ outcome: BackgroundUploadOutcome) async {
        if let running { await running.value }
        do {
            guard try await apply(outcome, to: operation) else { return }
        } catch is OutboxAbort {
            return
        } catch {
            failed()
            return
        }
        signals.send()
        await flush(trigger: .backgroundSession)
    }

    /// Settles the batch by the completion's outcome; true when the flush may continue.
    private func apply(_ outcome: BackgroundUploadOutcome, to operation: Int64) async throws -> Bool {
        guard try await store.operation(operation)?.state == .inFlight else {
            refusedRescues[operation] = nil
            return false
        }
        if let code = refusedRescues[operation], outcome != .acknowledged {
            return try await quarantineRefusedRescue(operation, code: code)
        }
        switch outcome {
        case .acknowledged:
            refusedRescues[operation] = nil
            try await step(.replied(operation))
            try await store.acknowledgeBatch(operation)
            diagnostics.record("acknowledged", operation: operation)
        case .rejected(let code):
            try await store.quarantine(operation, errorCode: code)
            diagnostics.record("quarantined", operation: operation)
        case .unverified:
            try await sendUnverified(operation)
        case .failed:
            // Another attempt for this batch that can still report back settles it instead.
            if let uploader, await uploader.hasOtherAttempt(operation) { return false }
            failed()
            return false
        }
        return true
    }

    /// The hub refused the in-process rescue and a background task for the batch has now reported
    /// back: the batch is quarantined once no other attempt can still commit. False while one can.
    func quarantineRefusedRescue(_ operation: Int64, code: String) async throws -> Bool {
        if let uploader, await uploader.hasOtherAttempt(operation) { return false }
        refusedRescues[operation] = nil
        try await store.quarantine(operation, errorCode: code)
        diagnostics.record("quarantined", operation: operation)
        return true
    }

    /// A 2xx without the task's own pin proof: the batch's points are sent once in process through
    /// `HubAPI.ingest`, a freshly pinned connection, and acknowledged on its success. A failure backs
    /// off; a refusal quarantines, since the background task has already finished.
    func sendUnverified(_ operation: Int64) async throws {
        let points = try await store.batchPoints(operation)
        diagnostics.record("unverified_reply", operation: operation)
        do {
            if points.isEmpty {
                // A deletion emptied it while the task ran; that task has now finished.
                try await store.acknowledgeEmptyBatch(operation)
            } else {
                try await runWithBackgroundTime { [self] in try await foregroundUpload(operation, points: points) }
                try await step(.replied(operation))
                try await store.acknowledgeBatch(operation)
            }
            diagnostics.record("acknowledged", operation: operation)
        } catch HubError.rejected(let status, let code, _) where !OutboxBackoff.retryableStatuses.contains(status) {
            try await store.quarantine(operation, errorCode: code)
            diagnostics.record("quarantined", operation: operation)
        }
    }

    // MARK: Stale check
    /// Flushes once `seconds` from now, so a background task that reaches `staleUploadAge` is
    /// rescued while the process runs. One check at a time: an earlier pending check is kept, and a
    /// check that finds the head task still young schedules the next one.
    func scheduleStaleCheck(in seconds: TimeInterval) {
        let due = now().addingTimeInterval(seconds)
        if staleCheck != nil, let staleCheckAt, staleCheckAt <= due { return }
        staleCheck?.cancel()
        staleCheckAt = due
        let sleep = deadlineSleep
        staleCheck = Task { [weak self] in
            // A second's margin, so the task's age has passed the limit when the check runs.
            do { try await sleep(max(0, seconds) + 1) } catch { return }
            await self?.staleCheckDue()
        }
    }

    func staleCheckDue() async {
        staleCheck = nil
        staleCheckAt = nil
        diagnostics.record("stale_check")
        await flush()
    }
}

extension StoreOutbox {
    /// The head batch is with the background uploader. While its task is young or its completion is
    /// being settled this throws `OutboxWaiting` (a young task gets a check at its stale age). Once
    /// the task is older than `staleUploadAge`, the exact body it submitted is sent once through
    /// `HubAPI.ingest` (a freshly pinned connection), even when a deletion has since emptied the
    /// batch, so a following hub delete covers every point the task could still deliver. The batch is
    /// acknowledged, and only then is the stale task cancelled. A failed attempt keeps the task, which
    /// may still deliver after a suspension, and backs off like any failure. A refusal cancels the
    /// task and quarantines the batch only once that task can no longer commit.
    func sendStaleUpload(_ operation: Int64, uploader: BackgroundBatchUploader) async throws {
        guard let age = await uploader.runningUploadAge(operation) else { throw OutboxWaiting() }
        guard age >= Self.staleUploadAge else {
            scheduleStaleCheck(in: Self.staleUploadAge - age)
            throw OutboxWaiting()
        }
        let points: [Point]
        switch await uploader.submittedBody(operation) {
        case .noTask:
            throw OutboxWaiting()
        case .body(let body):
            if let decoded = try? OverlandCodec.decodePoints(body) {
                points = decoded
            } else {
                try await abandonStaleTask(operation, uploader: uploader)
                return
            }
        case .missing:
            try await abandonStaleTask(operation, uploader: uploader)
            return
        }
        diagnostics.record("stale_upload", operation: operation, fields: ["task_age": .double(age)])
        do {
            try await runWithBackgroundTime { [self] in try await foregroundUpload(operation, points: points) }
        } catch HubError.rejected(let status, let code, _) where !OutboxBackoff.retryableStatuses.contains(status) {
            // The original request may still commit: the queue behind it stays closed until it cannot.
            await uploader.cancelUploads(operation)
            if await uploader.hasTask(operation) {
                refusedRescues[operation] = code
                throw OutboxWaiting()
            }
            throw HubError.rejected(status: status, code: code, message: "")
        }
        try await step(.replied(operation))
        try await store.acknowledgeBatch(operation)
        diagnostics.record("acknowledged", operation: operation)
        await uploader.cancelUploads(operation)
    }

    /// A stale task whose body can no longer be read: it is cancelled, and nothing behind it moves while
    /// the cancelled task still exists, since its original request may yet reach the hub. Once it has
    /// reported back, a batch a deletion emptied is acknowledged (there is nothing left to send, and a
    /// following hub delete can no longer be overtaken); any other batch is sent again as usual.
    func abandonStaleTask(_ operation: Int64, uploader: BackgroundBatchUploader) async throws {
        await uploader.cancelUploads(operation)
        if await uploader.hasTask(operation) { throw OutboxWaiting() }
        guard try await store.batchPoints(operation).isEmpty else { throw OutboxWaiting() }
        try await store.acknowledgeEmptyBatch(operation)
        diagnostics.record("acknowledged", operation: operation)
    }

    func foregroundUpload(_ operation: Int64, points: [Point]) async throws {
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
