import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Interface 7 on the watch through TrackexWatchSync: the phone context in, batches and the watch context out.
extension WatchTracker {
    func probeIfNeeded(at now: Date) {
        guard PresenceProbeDecision.shouldProbe(
            policy: policy, now: now, inFlight: probeID != nil, lastStarted: lastProbeStarted
        ) else { return }
        lastProbeStarted = now
        guard link.isReachable else { recordProbe("unreachable"); return }
        let id = UUID()
        probeID = id
        link.probe(reply: { [weak self] body in
            guard let self, self.probeID == id else { return }
            self.probeID = nil
            guard let body, (try? WatchPayloadCodec.decodePhoneContext(body)) != nil else {
                self.recordProbe("error")
                return
            }
            self.recordProbe("reply")
            self.receivedContext(body, atLaunch: false)
        }, failure: { [weak self] in
            guard let self, self.probeID == id else { return }
            self.probeID = nil
            self.recordProbe("error")
        })
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, self.probeID == id else { return }
            self.probeID = nil
            self.recordProbe("timeout")
        }
    }

    private func recordProbe(_ result: String) {
        record(.heartbeat, ["event": .string("probe"), "result": .string(result)])
    }

    /// A phone context: mode and threshold, the heartbeat at its own `heartbeat_at`, zones, then the
    /// acknowledgement, after which unacknowledged batches without an outstanding transfer are sent again.
    func receivedContext(_ body: Data, atLaunch: Bool) {
        start()
        let now = Date()
        let context: PhoneContext
        do {
            context = try WatchPayloadCodec.decodePhoneContext(body)
        } catch {
            record(.heartbeat, ["event": .string("context_rejected"), "error": .string("\(error)")])
            completeConnectivityTasksIfIdle()
            return
        }
        configure(from: context)
        let before = snapshot.policy
        let outcome = HeartbeatFeed.apply(heartbeatAt: context.heartbeatAt, to: &snapshot.policy, now: now)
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
            await tracker.acknowledge(ack)
            await tracker.flush(reason: "context")
            tracker.completeConnectivityTasksIfIdle()
        }
    }

    /// The staleness threshold always follows the phone; its mode only when `config_version` changed, so a
    /// replayed context does not undo a mode set on the watch.
    private func configure(from context: PhoneContext) {
        guard context.configVersion != snapshot.appliedConfigVersion || TimeInterval(context.staleAfterSeconds) != policy.staleAfter else {
            return
        }
        let before = snapshot.policy
        var updatedSnapshot = snapshot
        let actions = WatchPilotConfiguration.apply(
            context, policy: &updatedSnapshot.policy, appliedVersion: &updatedSnapshot.appliedConfigVersion)
        snapshot = updatedSnapshot
        settle(from: before, actions: actions, reason: "mode_change")
        save()
    }

    func acknowledge(_ ack: WatchAck?) async {
        guard let ack, let queue = openedQueue() else { return }
        do {
            let deleted = try await queue.acknowledge(ack)
            if deleted > 0 {
                record(.transfer, ["direction": .string("acked"), "acked_seq": .int(ack.ackedSeq), "batches_deleted": .int(deleted)])
            }
        } catch {
            record(.transfer, ["direction": .string("ack_failed"), "error": .string("\(error)")])
        }
        await refreshQueueCounts()
    }

    /// Persists any filter input a failed write left behind, then seals every pending point into batches and
    /// sends them with every unacknowledged batch that has no outstanding transfer. Points stay on the watch
    /// until the phone acknowledges their batch.
    func flush(reason: String) async {
        await persist(nil)
        guard let queue = openedQueue() else { return }
        do {
            try await queue.seal()
        } catch {
            record(.transfer, ["direction": .string("seal_failed"), "error": .string("\(error)")])
        }
        await resend(reason: reason)
        await publishWatchContext()
    }

    /// Sends again each unacknowledged batch WatchConnectivity no longer holds.
    func resend(reason: String = "resend") async {
        guard let queue = openedQueue() else { return }
        let batches = await queue.batchesToSend(outstanding: link.outstandingSeqs())
        let sent = Set(link.send(batches))
        for batch in batches where sent.contains(batch.seq) {
            record(.transfer, [
                "direction": .string("sent"), "seq": .int(batch.seq), "count": .int(batch.points.count), "reason": .string(reason)
            ])
        }
        await refreshQueueCounts()
    }

    func transferFinished(seq: Int?, error: String?) {
        var fields: [String: DiagnosticsValue] = ["direction": .string(error == nil ? "delivered" : "failed")]
        if let seq { fields["seq"] = .int(seq) }
        if let error { fields["error"] = .string(error) }
        record(.transfer, fields)
    }

    func publishWatchContext() async {
        guard let queue else { return }
        link.publish(await queue.context(state: policy.state))
    }

    func refreshQueueCounts() async {
        guard let queue else { return }
        pendingPoints = await queue.pendingPointCount
        unacknowledgedSeqs = await queue.unacknowledgedSeqs
    }

    func connectivityActivated() {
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
        pendingLogExports.insert(requestID)
        sendPendingLogs()
    }

    func sendPendingLogs() {
        guard link.isActivated else { logExportStatus = "Waiting for phone connection"; return }
        var pending = pendingLogExports
        defer { pendingLogExports = pending }
        do {
            try PilotLogTransfer.sendPending(&pending, snapshot: {
                let directory = PilotPaths.support.appendingPathComponent("log-exports/\(UUID().uuidString)")
                return try log.exportFile(into: directory)
            }, send: { url, id in link.sendLog(url, requestID: id) })
            logExportStatus = pending.isEmpty ? "Sending logs to phone" : "Waiting for phone connection"
        } catch {
            logExportStatus = "Export failed. Retry Export logs."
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
        guard link.isActivated, !link.hasContentPending else { return }
        completeConnectivityTasks()
    }

    private func completeConnectivityTasks() {
        let tasks = connectivityTasks
        connectivityTasks.removeAll()
        for task in tasks { task.setTaskCompletedWithSnapshot(false) }
    }
}
