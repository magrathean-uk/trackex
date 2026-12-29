import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// The acknowledgement a phone context carried, and whether it deleted a batch.
struct PhoneContextAck: Sendable {
    let ack: WatchAck?
    let deleted: Bool
}

/// Interface 7 on the watch through TrackexWatchSync: the phone context in, batches and the watch context out.
extension WatchTracker {
    /// A phone context: threshold, the heartbeat at its own `heartbeat_at`, zones, then the
    /// acknowledgement, after which unacknowledged batches without an outstanding transfer are sent again. A
    /// fresh heartbeat also marks where the phone is (`notePhoneHeard`).
    func receivedContext(_ body: Data, atLaunch: Bool) {
        start()
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        retryStateLoad()
        guard !stateLoadPending else {
            // WatchConnectivity keeps the context too, for a launch after this process.
            deferred.add(context: body, atLaunch: atLaunch)
            completeConnectivityTasksIfIdle()
            return
        }
        let now = Date()
        let context: PhoneContext
        do {
            context = try WatchPayloadCodec.decodePhoneContext(body)
        } catch {
            record(.heartbeat, ["event": .string("context_rejected"), "error": .string("\(error)")])
            completeConnectivityTasksIfIdle()
            return
        }
        if let request = eraseCheckpoint?.request, context.heartbeatAt < request.requestedAt { return }
        configure(from: context)
        let before = snapshot.policy
        var updated = before
        let outcome = HeartbeatFeed.apply(heartbeatAt: context.heartbeatAt, to: &updated, now: now)
        if updated != before { snapshot.policy = updated }
        if outcome.fed { notePhoneHeard(at: now) }
        record(.heartbeat, [
            "event": .string("context"), "age_s": .double(now.timeIntervalSince(context.heartbeatAt)),
            "fed": .bool(outcome.fed), "at_launch": .bool(atLaunch), "zones": .int(context.zones.count)
        ])
        settle(from: before, actions: outcome.actions, reason: "heartbeat")
        if context.zones != snapshot.phoneZones {
            snapshot.phoneZones = context.zones
            zonesChanged()
        }
        let ack = context.ack
        enqueue { tracker in
            let deleted = await tracker.acknowledge(ack)
            await tracker.flush(reason: "context", after: PhoneContextAck(ack: ack, deleted: deleted > 0))
            tracker.completeConnectivityTasksIfIdle()
        }
    }

    /// The staleness threshold follows the phone.
    private func configure(from context: PhoneContext) {
        guard context.configVersion != snapshot.appliedConfigVersion || TimeInterval(context.staleAfterSeconds) != policy.staleAfter else {
            return
        }
        let before = snapshot.policy
        var updatedSnapshot = snapshot
        updatedSnapshot.appliedConfigVersion = context.configVersion
        let actions = updatedSnapshot.policy.handle(
            .configure(staleAfter: TimeInterval(context.staleAfterSeconds)), at: Date())
        snapshot = updatedSnapshot
        settle(from: before, actions: actions, reason: "config_change")
        save()
    }

    /// Deletes the batches the phone acknowledged; returns how many.
    @discardableResult
    func acknowledge(_ ack: WatchAck?) async -> Int {
        guard let ack, let queue = openedQueue() else { return 0 }
        var deleted = 0
        let install = await queue.installID
        do {
            deleted = try await queue.acknowledge(ack)
            if deleted > 0 {
                record(.transfer, ["direction": .string("acked"), "acked_seq": .int(ack.ackedSeq), "batches_deleted": .int(deleted)])
                onReceipt?(deleted)
            }
        } catch {
            record(.transfer, ["direction": .string("ack_failed"), "error": .string("\(error)")])
        }
        // The install may have changed even when the final counter write failed.
        if await queue.installID != install {
            record(.alert, ["type": .string("queue_rolled_back"), "acked_seq": .int(ack.ackedSeq)])
            // What went out under the old install counts for nothing now.
            syncThrottle = WatchSyncThrottle()
        }
        await refreshQueueCounts()
        return deleted
    }

    /// What opening the queue put right. Lost points must not go unnoticed, and the log is the only place that says so.
    func recordRepairs(_ repairs: [WatchQueueRepair]) {
        for repair in repairs {
            switch repair {
            case .mainSetAside:
                record(.alert, ["type": .string("queue_main_set_aside")])
            case let .batchSetAside(seq):
                record(.alert, ["type": .string("queue_batch_set_aside"), "seq": .int(seq)])
            case let .batchSplit(seq, parts):
                record(.transfer, ["direction": .string("split"), "seq": .int(seq), "count": .int(parts)])
            }
        }
    }

    /// Persists any filter input a failed write left behind, then seals every pending point into batches and
    /// sends every batch not sent yet. Points stay on the watch until the phone acknowledges their batch. Only
    /// after a phone context (`reply`) are the other unacknowledged batches without an outstanding transfer sent
    /// again; those resends and the context republish are throttled (`WatchSyncThrottle`).
    func flush(reason: String, after reply: PhoneContextAck? = nil) async {
        await persist(nil)
        guard let queue = openedQueue() else { return }
        do {
            // Nothing a zone covers is sealed, also points queued before the zone arrived or by an older build.
            try await queue.reconcile(zones: snapshot.phoneZones)
            try await queue.seal()
        } catch {
            record(.transfer, ["direction": .string("seal_failed"), "error": .string("\(error)")])
        }
        await resend(reason: reason, after: reply, flushing: true)
        await publishWatchContext(after: reply)
    }

    /// Sends again each unacknowledged batch WatchConnectivity no longer holds; after a phone context or for a
    /// retry (`throttled`), only those the throttle allows; at any other flush (`flushing`), only those not sent
    /// yet. A retry that holds a batch back schedules the next one for the end of that batch's window. False when
    /// nothing could be sent now although batches may be due.
    @discardableResult
    func resend(
        reason: String = "resend", after reply: PhoneContextAck? = nil, flushing: Bool = false, throttled: Bool = false
    ) async -> Bool {
        // Until the stored state is read the zones are unknown, so nothing may go out.
        guard !stateLoadPending else { return false }
        guard let queue = openedQueue() else { return true }
        // Nothing a zone covers goes out, also from batches sealed before the zone arrived or by an older build, or
        // under zones a context brought while this waited on the queue (round 3 blocker 4). A sealed batch the zones
        // cover entirely is removed and never sent (`WatchBatchQueue.reconcile`); the floor passes its number. The
        // zones are checked again after the last await, and nothing here awaits between that check and `link.send`.
        // When the reconcile cannot be saved, or the zones keep changing, nothing is sent now.
        let selected: [WatchBatch]?
        do {
            selected = try await WatchBatchQueue.batchesUnderCurrentZones(
                queue, zones: { self.snapshot.phoneZones }, outstanding: { self.link.outstandingSeqs() })
        } catch {
            record(.transfer, ["direction": .string("reconcile_failed"), "error": .string("\(error)")])
            return false
        }
        guard var batches = selected else {
            record(.transfer, ["direction": .string("resend_deferred"), "reason": .string("zones_changing")])
            return false
        }
        let now = Date()
        if reply != nil || throttled {
            let allowed = syncThrottle.resendable(batches, ackDeleted: reply?.deleted ?? false, now: now)
            let allowedSeqs = Set(allowed.map(\.seq))
            if throttled, let held = batches.first(where: { !allowedSeqs.contains($0.seq) }),
               let delay = syncThrottle.retryAfterFailure(seq: held.seq, now: now) {
                scheduleRetry(after: delay)
            }
            batches = allowed
        } else if flushing {
            batches = syncThrottle.unsent(batches)
        }
        let sent = Set(link.send(batches))
        syncThrottle.noteSent(Array(sent), unacknowledged: await queue.unacknowledgedSeqs, now: now)
        for batch in batches where sent.contains(batch.seq) {
            record(.transfer, [
                "direction": .string("sent"), "seq": .int(batch.seq), "count": .int(batch.points.count), "reason": .string(reason)
            ])
        }
        await refreshQueueCounts()
        return true
    }

    /// A failed batch transfer schedules its own resend after that batch's throttle window (`WatchSyncThrottle`), so
    /// it does not wait for a later context, activation or flush.
    func transferFinished(seq: Int?, error: String?) {
        var fields: [String: DiagnosticsValue] = ["direction": .string(error == nil ? "delivered" : "failed")]
        if let seq { fields["seq"] = .int(seq) }
        if let error { fields["error"] = .string(error) }
        record(.transfer, fields)
        guard error != nil, let delay = syncThrottle.retryAfterFailure(seq: seq, now: Date()) else { return }
        scheduleRetry(after: delay)
    }

    /// The one pending retry. It resends under the throttle: another batch sent since the failure keeps its own
    /// window, and a batch still inside its window gets a retry of its own when that ends. A retry that could send
    /// nothing runs again after `WatchSyncThrottle.interval`: no flush sends a batch that already went out once.
    private func scheduleRetry(after delay: TimeInterval) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.enqueue { tracker in
                tracker.syncThrottle.retryRan()
                if await !tracker.resend(reason: "retry", throttled: true),
                   let delay = tracker.syncThrottle.retryAfterInterruption() {
                    tracker.scheduleRetry(after: delay)
                }
            }
        }
    }

    /// Publishes the watch context (schema 2, with the floor). After a phone context it goes out only when it
    /// changed, or when the phone's ack is behind the floor and the last republish is at least 60 s old.
    func publishWatchContext(after reply: PhoneContextAck? = nil) async {
        guard let queue else { return }
        // The state is read again after the await: a heartbeat may have changed it meanwhile, and the old state
        // must not go out after the new one.
        var state = policy.state
        var context = await queue.context(state: state, includeWaitingPoints: true)
        while state != policy.state {
            state = policy.state
            context = await queue.context(state: state, includeWaitingPoints: true)
        }
        guard !erasing, queue === self.queue else { return }
        // Only a context WatchConnectivity accepted counts as published; a refused one goes again next time.
        syncThrottle.publish(context, afterPhoneContext: reply != nil, phoneAck: reply?.ack, now: Date()) { link.publish($0) }
    }

    func refreshQueueCounts() async {
        guard let queue else { return }
        pendingPoints = await queue.pendingPointCount
        unacknowledgedPoints = await queue.unacknowledgedPointCount
    }

    func connectivityActivated() {
        guard started, !erasing, eraseCheckpoint?.isPending != true else { return }
        sendHeldPing()
        sendPendingLogs()
        enqueue { tracker in
            await tracker.resend()
            await tracker.publishWatchContext()
            tracker.completeConnectivityTasksIfIdle()
        }
    }

    /// Both the hidden watch control and the phone's queued request use this export path.
    func exportLogs(requestID: String = UUID().uuidString) {
        start()
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        pendingLogExports.insert(requestID)
        sendPendingLogs()
    }

    func sendPendingLogs() {
        guard link.isActivated else { logExportStatus = "Waiting for phone connection"; return }
        var pending = pendingLogExports
        defer { pendingLogExports = pending }
        do {
            try WatchLogTransfer.sendPending(&pending, snapshot: {
                let directory = TrackerPaths.support.appendingPathComponent("log-exports/\(UUID().uuidString)")
                do {
                    return try log.exportFile(into: directory)
                } catch {
                    // exportFile creates the directory before it can fail; do not leave it behind.
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
            }, send: { url, id in link.sendLog(url, requestID: id) })
            logExportStatus = pending.isEmpty ? "Sending logs to phone" : "Waiting for phone connection"
        } catch {
            logExportStatus = "Export failed. Try Export Logs again."
            record(.alert, ["type": .string("export_failed"), "error": .string("\(error)")])
        }
    }

    // MARK: WatchConnectivity background tasks

    func handleConnectivity(_ task: WKWatchConnectivityRefreshBackgroundTask) {
        start()
        connectivityTasks.append(task)
        link.activate()
        completeConnectivityTasksIfIdle()
        // Never hold a task past the system's budget (15 s wall time, after which watchOS kills the app), even when
        // no content arrives; each task has its own limit.
        Task {
            try? await Task.sleep(for: .seconds(10))
            guard let index = connectivityTasks.firstIndex(where: { $0 === task }) else { return }
            connectivityTasks.remove(at: index)
            task.setTaskCompletedWithSnapshot(false)
        }
    }

    func completeConnectivityTasksIfIdle() {
        guard eraseTask == nil, link.isActivated, !link.hasContentPending else { return }
        completeConnectivityTasks()
    }

    private func completeConnectivityTasks() {
        let tasks = connectivityTasks
        connectivityTasks.removeAll()
        for task in tasks { task.setTaskCompletedWithSnapshot(false) }
    }
}
