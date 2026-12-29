import Foundation
import TrackexCore

// Background uploads: settling completions, the in-process rescue of a stale task and its check.
extension StoreOutbox {
    func attachUploader() async {
        guard let uploader, !stopped else { return }
        // An overlapping flush waits for the session inventory and the sweep that follows it, so nothing is
        // sent while bodies are being sorted.
        if let attachment {
            await attachment.value
            return
        }
        let task = Task { [weak self, store] in
            // A refused batch still in flight keeps an empty body file: its task's result has not been settled.
            let refused = try? await store.refusedBatchesInFlight()
            let swept = await uploader.attach(keeping: refused.map(Set.init)) { [weak self] operation, outcome in
                await self?.finishBackgroundUpload(operation, outcome)
            }
            await self?.noteSweep(swept)
        }
        attachment = task
        await task.value
    }

    private func noteSweep(_ done: Bool) {
        sweepOwed = !done
    }

    /// Repeats a sweep that did not finish, with the refused batches read again. Only the drain calls this,
    /// between passes: nothing is sent, and no refusal kept, while it runs.
    func retryOwedSweep() async {
        guard sweepOwed, let uploader, !stopped else { return }
        let refused = try? await store.refusedBatchesInFlight()
        noteSweep(await uploader.sweep(keeping: refused.map(Set.init)))
    }

    /// Settles a batch whose background upload task completed, then continues the flush. Completions
    /// for one batch settle one after another, each reserved before anything is awaited. A completion
    /// for a batch no longer in flight (already settled, or a duplicate upload after a relaunch)
    /// changes nothing.
    func finishBackgroundUpload(_ operation: Int64, _ outcome: BackgroundUploadOutcome) async {
        guard !stopped else { return }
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
        // A failure that a running flush meets and backs off for while this settles is not counted again here.
        let mark = backoffs
        // Owed before anything that can fail, so a store failure does not lose the refusal.
        if outcome == .unverifiedRefusal { owedRefusals[operation, default: 0] += 1 }
        // A completion can come before the first pass; the marks are settled before it hands anything off again.
        do {
            try await settledHandoffs()
        } catch {
            // An unverified reply sends the batch again at once, which has to wait: it stays in flight, and the retry
            // finds its task gone. Every other outcome hands nothing off and is recorded all the same.
            guard outcome != .unverified else {
                if !(error is OutboxWaiting) { failed(unlessSince: mark) }
                return
            }
        }
        if let running { await running.value }
        guard !stopped else { return }
        do {
            guard try await apply(outcome, to: operation, mark: mark) else { return }
        } catch is OutboxAbort {
            return
        } catch {
            failed(unlessSince: mark)
            return
        }
        signals.send()
        await flush(trigger: .backgroundSession)
    }

    /// Settles the batch by the completion's outcome; true when the flush may continue.
    private func apply(_ outcome: BackgroundUploadOutcome, to operation: Int64, mark: UInt64) async throws -> Bool {
        // The task that was rescued (or refused a rescue) is gone: a later task starts afresh.
        rescueAttempts[operation] = nil
        guard let batch = try await store.operation(operation), batch.state == .inFlight else {
            owedRefusals[operation] = nil
            return false
        }
        // A 401 here leaves the pairing flagged; the hub may only be waiting for the end of a lost rotation. Asked
        // first, since a flagged pairing cannot tell how the hub takes uploads.
        if outcome == .failed, let client = hub as? HubClient { await client.renewFlaggedPairing() }
        if try await requiresManagedInput(operation) {
            owedRefusals[operation] = nil
            // The managed boundary requires a witnessed receipt to settle this operation.
            try await store.releaseHandoff(operation, mayLand: outcome != .acknowledged)
            // This completion still counts as uploading until `finish` returns, so a flush now would only
            // wait: come back once it is settled.
            scheduleStaleCheck(in: 0)
            return false
        }
        // Set when an in-process rescue was refused while this task was still out: its outcome decides first.
        let refusedInProcess = batch.errorCode
        // A task with no reply at all is what an unreachable hub looks like on the background path.
        noteReach(outcome == .lost ? HubError.unreachable : nil)
        switch outcome {
        case .acknowledged:
            try await step(.replied(operation))
            try await store.acknowledgeBatch(operation)
            diagnostics.record("acknowledged", operation: operation)
        case .rejected(let code):
            try await refused(operation, code: code, submitted: true)
        case .unverified:
            try await sendUnverified(operation)
        case .unverifiedRefusal:
            if let refusedInProcess {
                owedRefusals[operation] = nil
                try await refused(operation, code: refusedInProcess, submitted: true)
            } else if try await !countOwedRefusals(operation) {
                try? await store.releaseHandoff(operation, mayLand: false)
                failed(unlessSince: mark)
                return false
            }
        case .failed, .lost:
            return try await settleUnlanded(
                operation, lost: outcome == .lost, refusedInProcess: refusedInProcess, mark: mark)
        }
        return true
    }

    /// The task ended without landing. Without a kept refusal this backs off. With one, a reply settles
    /// it (the hub refused this exact body in process); no reply settles nothing, since the hub may still
    /// finish the task's request, so the batch and everything behind it wait until a relaunch finds the
    /// task gone (`sendBatch`).
    private func settleUnlanded(
        _ operation: Int64, lost: Bool, refusedInProcess: String?, mark: UInt64
    ) async throws -> Bool {
        guard let refusedInProcess else {
            // The task is over and the hub confirmed nothing: no transport holds the batch until the retry's handoff.
            try? await store.releaseHandoff(operation)
            failed(unlessSince: mark)
            return false
        }
        guard !lost else {
            lostAfterRefusal.insert(operation)
            diagnostics.record("refused_task_lost", operation: operation)
            return false
        }
        try await refused(operation, code: refusedInProcess, submitted: true)
        return true
    }

    /// Refusal-class replies without pin proof that one batch may have before the last is taken as a
    /// refusal (split under the same budget, or held).
    static let maxUnverifiedRefusals = 3
    /// The quarantine reason of a batch held after `maxUnverifiedRefusals` such replies.
    static let unverifiedRefusalCode = "unverified_refusal"

    /// A 2xx without the task's own pin proof: the batch's points are sent once in process through
    /// `HubAPI.ingest`, a freshly pinned connection, and acknowledged on its success. A failure backs
    /// off; a refusal quarantines, since the background task has already finished.
    func sendUnverified(_ operation: Int64) async throws {
        diagnostics.record("unverified_reply", operation: operation)
        refusedSubmissions.remove(operation)
        do {
            try await runWithBackgroundTime { [self] in
                // Read and submitted as one step with zone writes, as every handoff is (round 4 blocker 1).
                guard let upload = try await submitInProcess(operation) else {
                    // A deletion emptied it while the task ran; that task has now finished.
                    try await store.acknowledgeEmptyBatch(operation)
                    diagnostics.record("acknowledged", operation: operation)
                    return
                }
                let watchPrivacyGaps = try await withTaskCancellationHandler {
                    try await upload.value
                } onCancel: { upload.cancel() }
                try await acknowledgeLegacyInput(operation, watchPrivacyGaps: watchPrivacyGaps)
            }
        } catch HubError.rejected(let status, let code, _) where !OutboxBackoff.retryableStatuses.contains(status) {
            try await refused(operation, code: code)
        } catch {
            try? await store.releaseHandoff(operation, mayLand: Self.mayLand(after: error))
            throw error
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
    /// the task is older than `staleUploadAge` and the body file it submitted can be read and decoded,
    /// the records are sent once through `HubAPI.ingest` (a freshly pinned connection), even when
    /// a deletion has since emptied the batch, so a following hub delete covers every point the task
    /// could still deliver. On success the batch is acknowledged, and only then is the stale task
    /// cancelled. A permanent refusal does not settle what the task itself will do, so the refusal's
    /// code is kept on the batch (`PhoneStore.holdRefusal`), the task is left running and nothing
    /// behind the batch is released: the task's completion settles it (an acknowledgement stands; any
    /// other reply goes through `refused` with the kept code). A task that ends with no reply settles
    /// nothing, since the hub may still finish its request; a later process that finds the task gone applies
    /// the kept code (`settleKeptRefusal`). Anything else leaves the batch with its task, as before the rescue existed: no body
    /// to read means no rescue, and a failed attempt cancels nothing and releases nothing; the task's
    /// own completion decides, and one more attempt may follow no sooner than `staleUploadAge` later.
    func sendStaleUpload(_ operation: Int64, uploader: BackgroundBatchUploader) async throws {
        // While the process can send itself, a task left from a suspension is not waited for at all.
        let limit = await sendsInProcess() ? 0 : Self.staleUploadAge
        guard let age = await uploader.runningUploadAge(operation) else { throw OutboxWaiting() }
        guard age >= limit else {
            scheduleStaleCheck(in: limit - age)
            throw OutboxWaiting()
        }
        if let last = rescueAttempts[operation], now().timeIntervalSince(last) < Self.staleUploadAge {
            scheduleStaleCheck(in: Self.staleUploadAge - now().timeIntervalSince(last))
            throw OutboxWaiting()
        }
        guard let body = await uploader.submittedBody(operation), let records = try? OverlandCodec.decode(body) else {
            throw OutboxWaiting()
        }
        // Each record goes out under the device_id carried by the submitted body.
        let points = records.map { record in
            var point = record.point
            point.uploadDeviceID = record.deviceID
            return point
        }
        let identity = UploadIdentity(install: deviceID)
        rescueAttempts[operation] = now()
        diagnostics.record("stale_upload", operation: operation, fields: ["task_age": .double(age)])
        do {
            try await runWithBackgroundTime { [self] in try await foregroundUpload(operation, points: points, identity: identity) }
        } catch is CancellationError {
            throw CancellationError()
        } catch HubError.rejected(let status, let code, _) where !OutboxBackoff.retryableStatuses.contains(status) {
            rescueAttempts[operation] = nil
            try await store.holdRefusal(operation, errorCode: code)
            diagnostics.record("rescue_refused", operation: operation)
            throw OutboxWaiting()
        } catch {
            scheduleStaleCheck(in: Self.staleUploadAge)
            throw OutboxWaiting()
        }
        rescueAttempts[operation] = nil
        // One transaction acknowledges the batch and records that its task is still to be cancelled.
        try await acknowledgeLegacyInput(operation, watchPrivacyGaps: [], cancellingUpload: true)
        try await step(.rescueAcknowledged(operation))
        await uploader.cancelUploads(operation)
        try await step(.rescueCancelled(operation))
        // The cancelled task's request may already be at the hub (#91).
        try await store.cancelledHandoff(operation)
    }

    /// `prepared`, when given, is the body already encoded from the other arguments; the concrete client sends it as
    /// it is, and any other `HubAPI` takes the points.
    func foregroundUpload(
        _ operation: Int64, points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap] = [],
        prepared: PreparedUpload? = nil
    ) async throws {
        let start = ContinuousClock.now
        diagnostics.record("upload_task_created", operation: operation, fields: ["session": .string("foreground")])
        // The transport's own error code survives `HubError.unreachable` only through this binding.
        let cause = HubFailureCause()
        do {
            try await HubFailureCause.$current.withValue(cause) {
                if let prepared, let client = hub as? HubClient {
                    try await client.ingest(prepared)
                } else {
                    try await hub.ingest(points, identity: identity, watchPrivacyGaps: watchPrivacyGaps)
                }
            }
            diagnostics.record("task_completed", operation: operation, fields: [
                "http_status": .int(200), "duration": .double(start.duration(to: .now).timeInterval)
            ])
            noteReach(nil)
        } catch {
            noteReach(error)
            if case HubError.rejected = error { refusedSubmissions.insert(operation) }
            var fields = diagnostics.failure(error)
            if case HubError.unreachable = error { fields.merge(cause.fields) { _, real in real } }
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
