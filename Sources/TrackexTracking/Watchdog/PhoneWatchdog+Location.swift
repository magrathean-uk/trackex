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
    /// Checks can overlap (each awaits the notification centre). Every open and close of the Location
    /// episode in this process moves `locationEpisode` on. Right before the add, and again when the add
    /// returns, the alert is checked against the current authorisation (`currentAuthorization`) and that
    /// generation: it is not added when access is fine again or a newer check closed or reopened the
    /// episode, and one added meanwhile is taken back (R1-ALERTS round 4). The residual window is the hop
    /// from that check to the add (a few milliseconds); an add that lands in it is taken back when it
    /// returns, or by the next check. An alert not delivered (notifications refused or the add failed)
    /// leaves its own episode closed, so a later wake with access still bad tries again; it never closes a
    /// newer episode.
    ///
    /// The steps before the decision wait too, so a newer check can overtake this one there. Every check
    /// therefore decides on the authorisation as it is after them: read again, or else the newest one any
    /// check was called with, never its own older `authorization`.
    public func checkLocationAccess(_ authorization: LocationAuthorization, trigger: String) async {
        guard !retired else { return }
        newestAuthorization = authorization
        // Build 3 could leave either a pending location trigger or an already delivered alert.
        await centre.remove(identifiers: [WatchdogIdentifiers.leaveCircle])
        guard !retired else { return }
        await reconcileExplicitStop()
        guard !retired else { return }
        let authorization = currentAuthorization() ?? newestAuthorization ?? authorization
        var fields: [String: DiagnosticsValue] = [
            "trigger": .string(trigger), "authorization": .string(TrackingPipeline.name(of: authorization))
        ]
        guard let reason = Self.reason(for: authorization) else {
            if authorization == .always, episode.isLocationEpisodeOpen() {
                episode.setLocationEpisodeOpen(false)
                locationEpisode += 1
                fields["outcome"] = .string("closed")
                record("location_check", fields)
                silentAlertAccessFine()
                await removeLocationAlert()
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
        locationEpisode += 1
        let generation = locationEpisode
        fields["outcome"] = .string("scheduled")
        record("location_check", fields)
        // The immediate alert says the same: the pre-armed one would only repeat it later.
        cancelSilentAlert(reason: "location_alert")
        record("alert", ["reason": .string(reason.rawValue)])
        await locationRemoval?.value
        let result = await centre.scheduleReporting(
            Self.locationAlert(reason),
            stillWanted: { @MainActor [weak self] in self?.locationAlertWanted(generation) ?? false })
        recordNotification(result, reason: reason)
        await settleLocationAlert(result, generation: generation, trigger: trigger)
    }

    /// The alert that says why the Location access is not enough.
    private static func locationAlert(_ reason: WatchdogReason) -> WatchdogNotification {
        WatchdogNotification(
            identifier: WatchdogIdentifiers.locationAlert, reason: reason,
            title: "Tracking is off", body: reason == .locationOff
                ? "Location is switched off for trackex. Tap to restore it."
                : "Location is limited for trackex. Tap to restore Always and precise location.",
            trigger: .immediate)
    }

    /// Takes the Location alert back, after any earlier removal. A new alert waits for it before its add, so a
    /// removal that lands late never takes the alert of a newer episode.
    func removeLocationAlert() async {
        let previous = locationRemoval, centre = centre
        let removal = Task {
            await previous?.value
            await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
        }
        locationRemoval = removal
        await removal.value
    }

    /// Whether the Location alert of episode `generation` is still wanted: its episode is the current one
    /// and access is not fine now.
    func locationAlertWanted(_ generation: Int) -> Bool {
        !retired && generation == locationEpisode && !accessFineNow()
    }

    /// The current authorisation, read again now, allows tracking; false when it cannot be read.
    func accessFineNow() -> Bool {
        currentAuthorization().map { Self.reason(for: $0) == nil } ?? false
    }

    /// After a Location alert's add returns: takes it back when access is fine again or a newer check
    /// closed the episode meanwhile; leaves an alert a newer, reopened episode owns alone; closes its own
    /// episode when it was not delivered.
    func settleLocationAlert(_ result: WatchdogScheduleResult, generation: Int, trigger: String) async {
        guard !retired else {
            await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert])
            return
        }
        if generation != locationEpisode {
            // A newer check reopened the episode: its alert (same identifier) stands, and so does its episode.
            guard !episode.isLocationEpisodeOpen() else { return }
            // A newer check closed it while this one waited: anything this add left is stale.
            record("location_check", ["trigger": .string(trigger), "outcome": .string("retracted")])
            await removeLocationAlert()
            return
        }
        if accessFineNow() {
            // Access is fine again though no check has seen it yet (its callback is still to come).
            episode.setLocationEpisodeOpen(false)
            locationEpisode += 1
            record("location_check", ["trigger": .string(trigger), "outcome": .string("retracted")])
            silentAlertAccessFine()
            await removeLocationAlert()
            return
        }
        if case .scheduled = result { return }
        // Not delivered: the episode stays closed, so the next wake while access is bad alerts again.
        guard episode.isLocationEpisodeOpen() else { return }
        episode.setLocationEpisodeOpen(false)
        locationEpisode += 1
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
        case .withdrawn:
            fields["result"] = .string("withdrawn")
        }
        record("notification", fields)
    }
}
