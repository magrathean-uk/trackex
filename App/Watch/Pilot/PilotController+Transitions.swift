import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync

/// The `session` and `rearm` lines of a policy change, in the order the pilot report pairs them: an outing
/// opens before tracking starts and closes after it stops.
extension PilotController {
    func logTransitions(from before: WatchTrackingPolicy, to after: WatchTrackingPolicy, trigger: PilotTrigger, reason: String) {
        if snapshot.outing == nil, after.isOuting { openOuting(after) }
        let wasDormant = before.locationDemand == .dormant
        let isDormant = after.locationDemand == .dormant
        if wasDormant, !isDormant {
            let why = after.isTracking ? "takeover" : endReason(before, after, reason)
            record(.session, ["event": .string("dormant_end"), "reason": .string(why)])
        }
        if !before.isTracking, after.isTracking {
            spacing.reset()
            record(.session, [
                "event": .string("tracking_start"), "trigger": .string(trigger.rawValue), "touches": .int(trigger.touches),
                "mechanism": .string(after.mode.mechanism), "outing": .string(snapshot.outing?.id ?? "")
            ])
        }
        if before.isTracking, !after.isTracking {
            record(.session, ["event": .string("tracking_end"), "reason": .string(endReason(before, after, reason))])
        }
        if !wasDormant, isDormant {
            record(.session, ["event": .string("dormant_start"), "reason": .string(reason)])
        }
        if before.state == .needsReArm, after.state == .dormant {
            record(.rearm, ["event": .string("rearmed")])
        }
        if let outing = snapshot.outing, !after.isOuting {
            record(.session, ["event": .string("outing_end"), "outing": .string(outing.id)])
            snapshot.outing = nil
        }
        if before.phoneAbsent != after.phoneAbsent {
            record(.heartbeat, [
                "event": .string(after.phoneAbsent ? "phone_absent" : "phone_present"),
                "stale_after_s": .double(after.staleAfter)
            ])
        }
    }

    private func endReason(_ before: WatchTrackingPolicy, _ after: WatchTrackingPolicy, _ reason: String) -> String {
        before.phoneAbsent && !after.phoneAbsent ? "phone_returned" : reason
    }

    /// `outing_start` with where the phone was left: the last fix taken while it counted as present, and that
    /// position's zone when it lies inside one (the 300 m bar is then measured from the zone edge).
    private func openOuting(_ policy: WatchTrackingPolicy) {
        let outing = PilotOuting(id: UUID().uuidString.lowercased().prefix(8).description, started: Date())
        snapshot.outing = outing
        var fields: [String: DiagnosticsValue] = [
            "event": .string("outing_start"), "outing": .string(outing.id), "mechanism": .string(policy.mode.mechanism),
            "phone_absent": .bool(policy.phoneAbsent)
        ]
        if let left = snapshot.lastPresentFix {
            fields["phone_lat"] = .double(left.latitude)
            fields["phone_lon"] = .double(left.longitude)
            fields["phone_fix_age_s"] = .double(Date().timeIntervalSince(left.timestamp))
            if let zone = ZoneSleepTracker.deepest(left.coordinate, snapshot.zones) {
                fields["zone_lat"] = .double(zone.centre.latitude)
                fields["zone_lon"] = .double(zone.centre.longitude)
                fields["zone_radius_m"] = .double(zone.radiusMetres)
            }
        }
        record(.session, fields)
    }
}
