import Foundation
import TrackexCore

/// The Location access check run on every wake, and the notification centre's answer in the log.
extension PhoneWatchdog {
    /// The location check behind `appDidLaunch`, run on every wake the shell gets (`trigger` names it: a
    /// launch, the app coming to the front, an authorisation change, an unlock, a watch presence ping, an
    /// upload session event). Core Location neither relaunches nor wakes an app that lost Always, so any
    /// wake is the first chance to see the change. Every outcome is logged (`location_check`), and so is
    /// the notification centre's answer (`notification`), so a walk can be judged from the log alone.
    ///
    /// Checks can overlap (each awaits the notification centre). Each takes a sequence number: a check whose
    /// add returns after a newer check found access fine and closed the episode takes its alert back, and
    /// one whose alert was not delivered (notifications refused or the add failed) leaves the episode
    /// closed, so a later wake with access still bad tries again.
    public func checkLocationAccess(_ authorization: LocationAuthorization, trigger: String) async {
        locationCheck += 1
        let check = locationCheck
        // Build 3 could leave either a pending location trigger or an already delivered alert.
        await centre.remove(identifiers: [WatchdogIdentifiers.leaveCircle])
        await reconcileExplicitStop()
        var fields: [String: DiagnosticsValue] = [
            "trigger": .string(trigger), "authorization": .string(TrackingPipeline.name(of: authorization))
        ]
        guard let reason = Self.reason(for: authorization) else {
            if authorization == .always, episode.isLocationEpisodeOpen() {
                episode.setLocationEpisodeOpen(false)
                fields["outcome"] = .string("closed")
                record("location_check", fields)
                silentAlertAccessFine()
                await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
            } else {
                fields["outcome"] = .string("ok")
                record("location_check", fields)
                silentAlertAccessFine()
            }
            return
        }
        guard !episode.isLocationEpisodeOpen() else {
            fields["outcome"] = .string("suppressed")
            fields["reason"] = .string("episode_open")
            if let delivered = await centre.isDelivered(WatchdogIdentifiers.locationAlert) {
                fields["delivered"] = .bool(delivered)
            }
            record("location_check", fields)
            return
        }
        episode.setLocationEpisodeOpen(true)
        fields["outcome"] = .string("scheduled")
        record("location_check", fields)
        // The immediate alert says the same: the pre-armed one would only repeat it later.
        cancelSilentAlert(reason: "location_alert")
        record("alert", ["reason": .string(reason.rawValue)])
        let result = await centre.scheduleReporting(WatchdogNotification(
            identifier: WatchdogIdentifiers.locationAlert, reason: reason,
            title: "Tracking is off", body: reason == .locationOff
                ? "Location is switched off for trackex. Tap to restore it."
                : "Location is limited for trackex. Tap to restore Always and precise location.",
            trigger: .immediate))
        recordNotification(result, reason: reason)
        await settleLocationAlert(result, check: check, trigger: trigger)
    }

    /// After a Location alert's add: takes it back when a newer check closed the episode meanwhile, and
    /// leaves the episode closed when it was not delivered.
    func settleLocationAlert(_ result: WatchdogScheduleResult, check: Int, trigger: String) async {
        if check != locationCheck, !episode.isLocationEpisodeOpen() {
            // A newer check found access restored while this one waited: its alert is stale.
            record("location_check", ["trigger": .string(trigger), "outcome": .string("retracted")])
            await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
            return
        }
        if case .scheduled = result { return }
        // Not delivered: the episode stays closed, so the next wake while access is bad alerts again.
        guard episode.isLocationEpisodeOpen() else { return }
        episode.setLocationEpisodeOpen(false)
        record("location_check", ["trigger": .string(trigger), "outcome": .string("not_delivered")])
    }

    /// Whether a delivered notification may be shown in front (`willPresent`): a Location alert is stale
    /// once access is fine again (it is being taken back), every other alert is shown.
    public nonisolated static func presentable(_ identifier: String, authorization: LocationAuthorization) -> Bool {
        identifier != WatchdogIdentifiers.locationAlert || reason(for: authorization) != nil
    }

    func recordNotification(_ result: WatchdogScheduleResult, reason: WatchdogReason) {
        var fields: [String: DiagnosticsValue] = ["reason": .string(reason.rawValue)]
        switch result {
        case .scheduled(let alerts):
            fields["result"] = .string("scheduled")
            if let alerts { fields["alert_setting"] = .string(alerts) }
        case .notAuthorised(let status):
            fields["result"] = .string("not_authorised")
            fields["status"] = .string(status)
        case .failed(let code):
            fields["result"] = .string("failed")
            fields["error"] = .string(code)
        }
        record("notification", fields)
    }
}
