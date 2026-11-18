import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync

/// Mechanism A's presence ping and the pilot's session lines.
extension WatchTracker {
    /// The policy asks the phone whether it is nearby: a queued transfer that wakes the phone app, which
    /// answers with a fresh heartbeat. The policy is woken when the wait is over.
    func sendPresencePing() {
        let ping = PresencePing(sentAt: policy.pendingTakeoverSince ?? Date())
        let queued = link.sendPresencePing(ping)
        record(.session, [
            "event": .string("presence_ping"), "id": .string(ping.id.uuidString.lowercased()), "queued": .bool(queued)
        ])
        presenceTimer?.cancel()
        presenceTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(WatchTrackingPolicy.presenceWait + 1)) } catch { return }
            self?.dispatch(.presenceTimeout, reason: "presence_timeout")
        }
    }

    /// A pending takeover ended: the phone answered, the wait ran out or the watch stopped moving. An
    /// undelivered ping is withdrawn.
    func presenceResolved(from before: WatchTrackingPolicy) {
        guard let since = before.pendingTakeoverSince, !policy.isTakeoverPending else { return }
        presenceTimer?.cancel()
        presenceTimer = nil
        link.cancelPresencePings()
        let outcome: String
        if !policy.phoneAbsent {
            outcome = "phone_nearby"
        } else if policy.isTracking {
            outcome = "takeover"
        } else {
            outcome = policy.state == .dormant ? "not_moving" : "cancelled"
        }
        record(.session, [
            "event": .string("presence_end"), "outcome": .string(outcome), "waited_s": .double(Date().timeIntervalSince(since))
        ])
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
