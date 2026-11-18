import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync

/// Mechanism A's presence ping and answer, and the pilot's session lines.
extension WatchTracker {
    /// The policy asks the phone whether it is near: `activePing` as a queued transfer that wakes the phone
    /// app, which answers with its last known fix and a fresh heartbeat. Before WatchConnectivity activates
    /// the ping is held and goes out at activation. The policy is woken when the wait is over.
    func sendPresencePing() {
        guard let ping = policy.activePing else { return }
        let queued = link.sendPresencePing(ping)
        unsentPing = queued ? nil : ping
        record(.session, [
            "event": .string("presence_ping"), "id": .string(ping.id.uuidString.lowercased()), "queued": .bool(queued)
        ])
        startPresenceTimer()
    }

    /// Wakes the policy when the wait is over, measured from when the ping was asked for, so a ping held until
    /// activation keeps its original deadline.
    func startPresenceTimer() {
        presenceTimer?.cancel()
        presenceTimer = nil
        guard let since = policy.pendingTakeoverSince else { return }
        let wait = max(0, since.addingTimeInterval(WatchTrackingPolicy.presenceWait).timeIntervalSinceNow) + 1
        presenceTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            self?.dispatch(.presenceTimeout, reason: "presence_timeout")
        }
    }

    /// At activation: the ping held since before it goes out, while its answer can still count. A context
    /// that activation handed over has already been applied.
    func sendHeldPing() {
        guard let ping = unsentPing else { return }
        guard policy.acceptsAnswer(to: ping.id, at: Date()) else {
            unsentPing = nil
            return
        }
        guard link.sendPresencePing(ping) else { return }
        unsentPing = nil
        record(.session, [
            "event": .string("presence_ping"), "id": .string(ping.id.uuidString.lowercased()), "queued": .bool(true),
            "held": .bool(true)
        ])
    }

    /// A pending takeover ended: the phone answered, a heartbeat arrived, the wait ran out or the watch stopped
    /// moving. An undelivered ping is withdrawn only when nobody needs its answer (`withdrawsPing`).
    func presenceResolved(from before: WatchTrackingPolicy, reason: String) {
        guard let since = before.pendingTakeoverSince,
              let outcome = PresenceOutcome.between(before, policy, reason: reason) else { return }
        presenceTimer?.cancel()
        presenceTimer = nil
        if outcome.withdrawsPing {
            link.cancelPresencePings()
            unsentPing = nil
        }
        record(.session, [
            "event": .string("presence_end"), "outcome": .string(outcome.rawValue),
            "waited_s": .double(Date().timeIntervalSince(since))
        ])
    }

    /// The phone answered a ping. The verdict compares the phone's fix with the watch's current one; the
    /// policy takes it only for the latest ping. Near with a phone fix: that fix is where the phone is, and
    /// the anchor of the dormant distance signal. The line carries the distance, never a position.
    func receivedAnswer(_ answer: PresenceAnswer) {
        start()
        let now = Date()
        let watch = currentFix(at: now)?.presenceFix
        let verdict = answer.verdict(watch: watch)
        let matched = policy.acceptsAnswer(to: answer.pingID, at: now)
        var fields: [String: DiagnosticsValue] = [
            "event": .string("presence_answer"), "id": .string(answer.pingID.uuidString.lowercased()),
            "verdict": .string(verdict.rawValue), "matched": .bool(matched),
            "phone_fix": .bool(answer.fix?.isUsable ?? false), "watch_fix": .bool(watch?.isUsable ?? false)
        ]
        if let distance = answer.distance(watch: watch) { fields["distance_m"] = .double(distance.rounded()) }
        record(.session, fields)
        if matched {
            let near = verdict == .near
            if near { anchorToPhone(answer.fix, at: now) }
            dispatch(.presenceAnswer(id: answer.pingID, near: near), at: now, reason: near ? "phone_near" : PresenceOutcome.farReason)
            if near { save() }
        }
        completeConnectivityTasksIfIdle()
    }

    /// A near answer: the phone's own fix marks where it is; without one, the watch's position does.
    private func anchorToPhone(_ fix: PresenceAnswer.Fix?, at now: Date) {
        guard let fix, fix.isUsable else {
            snapshot.anchorAtPhone = false
            notePhoneHeard(at: now)
            return
        }
        let anchor = MotionAnchor(fix)
        snapshot.phonePosition = anchor
        snapshot.motionAnchor = anchor
        snapshot.anchorAtPhone = true
    }

    /// A fresh heartbeat marks where the phone is: the watch's current position, or nothing when the watch has
    /// none (the next fix while the phone is present sets it). A phone fix from a near answer stays.
    func notePhoneHeard(at now: Date) {
        guard !snapshot.anchorAtPhone else { return }
        let here = currentFix(at: now).map { MotionAnchor($0) }
        if snapshot.phonePosition != here { snapshot.phonePosition = here }
        if snapshot.motionAnchor != here { snapshot.motionAnchor = here }
    }

    /// The session lines `tools/pilot/report.py` reads, for the change from `before` to the current policy.
    func logSessionTransitions(from before: WatchTrackingPolicy, reason: String) {
        let lines = SessionTransition.between(before, policy, reason: reason, outingOpen: snapshot.outingID != nil)
        for line in lines {
            switch line {
            case .outingStart:
                startOuting()
            case .trackingStart:
                let pressed = reason == "press"
                var fields: [String: DiagnosticsValue] = [
                    "event": .string("tracking_start"), "trigger": .string(pressed ? (pressTrigger ?? "app") : "auto"),
                    "touches": .int(pressed ? 1 : 0), "mechanism": .string(policy.mode.mechanism)
                ]
                if let outing = snapshot.outingID { fields["outing"] = .string(outing) }
                record(.session, fields)
            case .dormantStart:
                record(.session, ["event": .string("dormant_start"), "reason": .string(reason)])
            case let .dormantEnd(why):
                record(.session, ["event": .string("dormant_end"), "reason": .string(why)])
            case .outingEnd:
                if let outing = snapshot.outingID {
                    record(.session, ["event": .string("outing_end"), "outing": .string(outing)])
                }
                snapshot.outingID = nil
            }
        }
    }

    /// Opens an outing where the phone was last heard (the watch's position at the last fresh heartbeat), with
    /// the zone around that place if there is one.
    private func startOuting() {
        let outing = UUID().uuidString.lowercased()
        snapshot.outingID = outing
        var fields: [String: DiagnosticsValue] = [
            "event": .string("outing_start"), "outing": .string(outing), "mechanism": .string(policy.mode.mechanism)
        ]
        if let phone = snapshot.phonePosition {
            fields["phone_lat"] = .double(phone.latitude)
            fields["phone_lon"] = .double(phone.longitude)
            if let zone = ZoneSleepTracker.deepest(phone.coordinate, snapshot.zones) {
                fields["zone_lat"] = .double(zone.centre.latitude)
                fields["zone_lon"] = .double(zone.centre.longitude)
                fields["zone_radius_m"] = .double(zone.radiusMetres)
            }
        }
        record(.session, fields)
    }
}
