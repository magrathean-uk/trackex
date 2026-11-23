import Foundation
import TrackexCore

/// The pre-armed "Tracking is off" alert (DEC 23 Nov 22:40). A suspended app that loses Always or has
/// Location Services switched off gets no wake to notice it, so while the phone records movement one
/// time-trigger notification stays pending about `silentSeconds` ahead and every stored fix pushes it
/// forward (at most once per `silentPushSeconds`). It is removed whenever recording goes legitimately
/// quiet (a pause, a zone sleep, an explicit stop), so it shows only when recording stopped without any
/// of those: it never shows while tracking is healthy. Every arm, push and cancel is logged
/// (`silent_alert`); the fire is the notification itself.
///
/// Every usable fix the engine receives pushes it too (`usableFixReceived`), stored or not: an open stay
/// stores nothing while the phone stays within its radius, and that is healthy recording.
///
/// Ordering (R1-ALERTS round 3): each arm and cancel takes a new `silent.generation`. A cancel removes the
/// request at once, never queued behind a push that is still waiting on the notification centre; a push
/// whose generation is stale skips its add, and one whose add returns after a cancel removes what it added.
///
/// Known iOS limit (lead ruling, 23 Nov): an app already paused or asleep in a zone has no alert pending.
/// If Always is revoked or Location Services switched off while it is suspended and no later wake comes
/// (no unlock, upload, Health delivery, foreground or region event), no app code runs and nothing alerts.
extension PhoneWatchdog {
    nonisolated static let silentSeconds: TimeInterval = 600
    nonisolated static let silentPushSeconds: TimeInterval = 60

    /// The engine's activity changed (`PhoneTrackingEngine.onActivity`, as the app wires it).
    public func trackingActivityChanged(_ activity: TrackingActivity) {
        switch activity {
        case .moving:
            silent.moving = true
            armSilentAlert(action: "armed")
        case .quiet(let reason):
            silent.moving = false
            cancelSilentAlert(reason: reason.rawValue)
        }
    }

    /// A stored phone fix of the current recording: pushes the pending alert forward, rate-limited, or
    /// arms it again if a location check took it back while the engine kept recording.
    func silentAlertFix() {
        guard silent.moving else { return }
        guard let pushed = silent.pushedAt else {
            armSilentAlert(action: "armed")
            return
        }
        guard clock().timeIntervalSince(pushed) >= Self.silentPushSeconds else { return }
        armSilentAlert(action: "pushed")
    }

    /// Any usable fix the current recording received, stored or not (`PhoneTrackingEngine.onUsableFix`):
    /// pushes the pending alert like a stored fix does.
    public func usableFixReceived() {
        silentAlertFix()
    }

    /// The location check found access fine: an alert that may be pending from an earlier recording is
    /// taken back, unless the phone is recording movement now (then its fixes keep pushing it, and a
    /// moving engine that stores nothing for ten minutes is exactly what it reports).
    func silentAlertAccessFine() {
        guard !silent.moving else { return }
        cancelSilentAlert(reason: "access_ok")
    }

    func armSilentAlert(action: String) {
        silent.pushedAt = clock()
        silent.maybePending = true
        silent.generation += 1
        let generation = silent.generation
        record("silent_alert", ["action": .string(action)])
        let centre = centre
        let fresh = action == "armed"
        enqueueNotification { [weak self] in
            // A cancel or a newer arm since this was queued owns the request now.
            guard let self, self.silent.generation == generation else { return }
            // A fresh arm also takes back one that already fired (recording has resumed). Scheduling
            // replaces the pending request; only a refusal adds a line.
            if fresh { await centre.remove(identifiers: [WatchdogIdentifiers.silentAlert]) }
            guard self.silent.generation == generation else { return }
            let result = await centre.scheduleReporting(Self.silentNotification)
            // An await boundary: a cancel during the call already removed the request, perhaps before this
            // add landed, so the stale add is taken back. A newer arm is queued behind this step.
            if self.silent.generation != generation, !self.silent.maybePending {
                await centre.remove(identifiers: [WatchdogIdentifiers.silentAlert])
                return
            }
            if case .scheduled = result { return }
            self.recordNotification(result, reason: .notRunningWhileMoving)
        }
    }

    /// Removes the pending alert at once, not behind queued scheduling (a push held in the notification
    /// centre must not keep an old request alive through a legitimate quiet). Logged once per armed alert
    /// (or once per process for one an earlier process may have left pending), so frequent wakes do not
    /// fill the log. Returns the removal, which Stop and exit awaits.
    @discardableResult
    func cancelSilentAlert(reason: String) -> Task<Void, Never> {
        silent.pushedAt = nil
        guard silent.maybePending else { return Task {} }
        silent.maybePending = false
        silent.generation += 1
        record("silent_alert", ["action": .string("cancelled"), "reason": .string(reason)])
        let centre = centre
        return Task { await centre.remove(identifiers: [WatchdogIdentifiers.silentAlert]) }
    }

    nonisolated static let silentNotification = WatchdogNotification(
        identifier: WatchdogIdentifiers.silentAlert, reason: .notRunningWhileMoving, title: "Tracking is off",
        body: "trackex has recorded nothing for 10 minutes while you were moving. Open it to restart recording "
            + "and check that Location is set to Always.",
        trigger: .after(seconds: silentSeconds))
}

/// The silent-tracking alert's state in this process.
struct SilentAlertState {
    /// The engine's last reported activity was `moving`.
    var moving = false
    /// When this process last scheduled the alert; nil when it is not armed.
    var pushedAt: Date?
    /// An alert may be pending: true at launch (an earlier process may have left one) and after each arm.
    var maybePending = true
    /// Moves on with every arm and cancel, so a queued or in-flight push that is stale drops its add.
    var generation = 0
}
