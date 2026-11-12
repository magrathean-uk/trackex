import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Interface 7 on the watch: the phone context in, batches and the watch context out.
extension PilotController {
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
        lastContextAt = now
        configure(from: context)
        let before = snapshot.policy
        let outcome = HeartbeatFeed.apply(heartbeatAt: context.heartbeatAt, to: &snapshot.policy, now: now)
        record(.heartbeat, [
            "event": .string("context"), "heartbeat_at": .int(Int((context.heartbeatAt.timeIntervalSince1970 * 1000).rounded())),
            "age_s": .double(now.timeIntervalSince(context.heartbeatAt)), "fed": .bool(outcome.fed),
            "at_launch": .bool(atLaunch), "config_version": .int(context.configVersion), "zones": .int(context.zones.count)
        ])
        settle(from: before, actions: outcome.actions, trigger: .auto, reason: "heartbeat")
        if context.zones != snapshot.phoneZones {
            snapshot.phoneZones = context.zones
            zonesChanged()
        }
        Task {
            await acknowledge(context.ack)
            await flush(reason: "context")
            completeConnectivityTasksIfIdle()
        }
    }

    /// The staleness threshold always follows the phone; its mode only when `config_version` changed, so a
    /// replayed context does not undo a mode set on the watch's Diagnostics screen.
    private func configure(from context: PhoneContext) {
        let changed = context.configVersion != snapshot.appliedConfigVersion
        let mode = changed ? context.mode : policy.mode
        let staleAfter = TimeInterval(context.staleAfterSeconds)
        guard mode != policy.mode || staleAfter != policy.staleAfter || changed else { return }
        snapshot.appliedConfigVersion = context.configVersion
        dispatch(.configure(mode: mode, staleAfter: staleAfter), reason: "mode_change")
        save()
        if changed {
            record(.session, [
                "event": .string("mode"), "mechanism": .string(mode.mechanism), "set_on": .string("phone"),
                "stale_after_s": .double(staleAfter), "config_version": .int(context.configVersion)
            ])
        }
    }

    private func acknowledge(_ ack: WatchAck?) async {
        guard let queue, let ack else { return }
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

    /// Seals every pending point into batches and sends them with every unacknowledged batch that has no
    /// outstanding transfer. Points stay on the watch until the phone acknowledges their batch.
    func flush(reason: String) async {
        guard let queue else { return }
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
        guard let queue else { return }
        let batches = await queue.batchesToSend(outstanding: link.outstandingSeqs())
        let sent = Set(link.send(batches))
        for batch in batches where sent.contains(batch.seq) {
            record(.transfer, [
                "direction": .string("sent"), "seq": .int(batch.seq), "count": .int(batch.points.count), "reason": .string(reason)
            ])
        }
        if !sent.isEmpty { lastSendAt = Date() }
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
        installID = await queue.installID
    }

    func connectivityActivated() {
        Task {
            await resend()
            await publishWatchContext()
            completeConnectivityTasksIfIdle()
        }
    }

    // MARK: WatchConnectivity background tasks

    func handleConnectivity(_ task: WKWatchConnectivityRefreshBackgroundTask) {
        start()
        record(.wake, ["task": .string("connectivity"), "app_state": .string(appStateName)])
        connectivityTasks.append(task)
        link.activate()
        completeConnectivityTasksIfIdle()
        // Never hold a task past the system's budget, even when no content arrives.
        Task {
            try? await Task.sleep(for: .seconds(20))
            completeConnectivityTasks()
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
