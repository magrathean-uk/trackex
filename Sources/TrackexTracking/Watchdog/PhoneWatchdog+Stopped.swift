import Foundation
import TrackexCore

/// The "Tracking has stopped" alert, scheduled at the exit for the end of the grace period. iOS may suspend the app
/// well before the 60 seconds are over (background time is about half that), and a suspended app decides nothing:
/// the pending request fires without it, as the silent alert does.
///
/// It is taken back when a point of the current recording is stored, the engine sleeps in a zone or tracking stops.
/// An expiry that still runs in the process finds it scheduled, opens the episode and posts nothing itself; it posts
/// at once only when the scheduled one was refused or already taken back. A drain still settling at the end of the
/// grace period can let the alert show for a few seconds before a sleep takes it back.
extension PhoneWatchdog {
    /// Schedules the alert for the end of the running grace period, unless it already is. Only a confirmed recovery
    /// asks for it: a tentative probe never alerts on its own.
    func armStoppedAlert() {
        let due = stoppedAlert.due
        guard stoppedAlert.armedFor != due else { return }
        clearStoppedAlert()
        // An explicit stop before this recording no longer explains an alert the next launch finds.
        episode.setStopPending(false)
        stoppedAlert.armedFor = due
        stoppedAlert.maybePending = true
        let generation = stoppedAlert.generation
        let centre = centre
        enqueueNotification { [weak self] in
            // Taken back or replaced while this was queued.
            guard let self, self.stoppedAlert.generation == generation else { return }
            // The grace period ran out in the queue: the expiry posts the alert.
            let left = due.timeIntervalSince(self.clock())
            guard left > 0 else { return }
            let result = await centre.scheduleReporting(Self.stoppedNotification(.after(seconds: left)))
            // An await boundary: whatever took it back meanwhile queued its removal behind this step.
            guard self.stoppedAlert.generation == generation else { return }
            if case .scheduled = result {
                self.stoppedAlert.scheduled = true
            } else {
                self.recordNotification(result, reason: .notRunningWhileMoving)
            }
        }
    }

    /// Takes back an alert no episode owns: the one scheduled at an exit, or one an earlier process left. Nothing
    /// is asked of the notification centre when there is none.
    func withdrawStoppedAlert() {
        if stoppedAlert.maybePending { removeStoppedAlert() }
    }

    /// Removes the alert, pending or delivered, after everything decided before it.
    @discardableResult
    func removeStoppedAlert() -> Task<Void, Never> {
        clearStoppedAlert()
        let centre = centre
        return enqueueNotification { await centre.remove(identifiers: [WatchdogIdentifiers.stoppedAlert]) }
    }

    /// Forgets the scheduled alert, so a queued or in-flight add of it is stale.
    func clearStoppedAlert() {
        stoppedAlert.armedFor = nil
        stoppedAlert.scheduled = false
        stoppedAlert.maybePending = false
        stoppedAlert.generation += 1
    }

    /// The alert was tapped after the grace period, before the suspended app's expiry ran: the tap decides what the
    /// expiry would have, so the expiry does not alert a second time.
    func settleTappedRecovery() {
        guard let current = recovery, current.confirmed, stoppedAlert.due <= clock(),
              isCurrentRecording(current.generation) else { return }
        endRecovery()
        openStoppedEpisode(for: current.generation)
    }

    func openStoppedEpisode(for generation: Int) {
        setStoppedEpisode(true)
        stoppedAlert.episodeSince = stoppedAlert.due.addingTimeInterval(-TimeInterval(Self.graceSeconds))
        // A later episode is not the explicitly stopped recording's: the next launch keeps it.
        episode.setStopPending(false)
        episodeOwner = generation
        episodeToken += 1
        record("alert", ["reason": .string(WatchdogReason.notRunningWhileMoving.rawValue)])
    }

    nonisolated static func stoppedNotification(_ trigger: WatchdogTrigger) -> WatchdogNotification {
        WatchdogNotification(
            identifier: WatchdogIdentifiers.stoppedAlert, reason: .notRunningWhileMoving,
            title: "Tracking has stopped", body: "You are on the move. Tap to resume.", trigger: trigger)
    }
}

/// The scheduled stopped alert's state in this process.
struct StoppedAlertState {
    /// When the latest grace period ends.
    var due = Date.distantPast
    /// The deadline the alert was last scheduled for; nil when it is not armed.
    var armedFor: Date?
    /// The notification centre took the add.
    var scheduled = false
    /// An alert may be pending or delivered without an episode that owns it: true at launch (an earlier process may
    /// have been ended during its grace period) and after each arm.
    var maybePending = true
    /// When the grace period of the latest episode opened in this process began.
    var episodeSince: Date?
    /// Moves on with every arm and removal.
    var generation = 0
}
