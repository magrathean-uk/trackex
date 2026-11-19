import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Arming under A (arm, the single re-arm notification after a restart and its tap, and the dead-man
/// notification that stands in for it when the app stops running) and the press and nudge under B.
extension WatchTracker {
    /// How far ahead the dead-man notification sits while A is armed: well beyond the background refresh, which
    /// watchOS often delivers late, so a suspended but armed app does not raise it.
    static let deadManDelay: TimeInterval = 60 * 60
    /// How often the running app pushes it forward.
    static let deadManRefresh: TimeInterval = 5 * 60

    /// One press from the Action button or the complication: B starts full tracking; A arms, or re-arms
    /// after a restart; already armed, a success haptic shows the press counted and nothing changes. `via`
    /// names the control for the pilot log: `action_button`, `complication` or `app`.
    func onePress(via: String = "app") {
        start()
        pressTrigger = via
        defer { pressTrigger = nil }
        switch (policy.mode, policy.state) {
        case (.a, .needsReArm): reArmTapped(via: "press")
        case (.a, .dormant), (.a, .full), (.a, .zoneSleep): WKInterfaceDevice.current().play(.success)
        case (.a, _):
            motion.start()
            dispatch(.arm, reason: "arm")
        case (.b, _): dispatch(.startPressed, reason: "press")
        }
    }

    func stopPressed() { dispatch(.stopPressed, reason: "stopped") }

    /// The re-arm notification's tap, or a press while `needs-re-arm` is set: tracking is armed again.
    func reArmTapped(via: String = "notification") {
        start()
        motion.start()
        record(.rearm, ["event": .string("tapped"), "via": .string(via)])
        dispatch(.reArmTapped, reason: "rearm")
    }

    /// The watch-mode switch, set on the watch; the phone's switch arrives with its context.
    func setMode(_ mode: WatchMode) {
        guard mode != policy.mode else { return }
        dispatch(.configure(mode: mode, staleAfter: policy.staleAfter), reason: "mode_change")
    }

    /// Reads the watch notification permission and logs a `notification_access` line when it differs from the
    /// last read (so once per launch, and again if G changes it). The status screen warns from it.
    func refreshNotificationAccess() {
        Task {
            let access = await notifications.accessNow()
            guard access != notificationAccess else { return }
            notificationAccess = access
            record(.session, Self.accessFields(access, event: "notification_access"))
        }
    }

    static func accessFields(_ access: NotificationAccess, event: String? = nil) -> [String: DiagnosticsValue] {
        var fields: [String: DiagnosticsValue] = [
            "notification_authorization": .string(access.authorization), "notification_alert": .string(access.alert)
        ]
        if let event { fields["event"] = .string(event) }
        return fields
    }

    /// Posts the episode's one re-arm notification if it is still owed (it failed or the process ended
    /// before it was posted); nothing while one is being posted or once it has been.
    func postOwedReArmNotification() {
        guard snapshot.reArm.owesNotification, policy.state == .needsReArm, !postingReArm else { return }
        postingReArm = true
        Task {
            defer { postingReArm = false }
            var fields: [String: DiagnosticsValue] = ["event": .string("notification_posted")]
            // Posting succeeds with alerts off, so the setting is logged beside the result.
            let access = await notifications.accessNow()
            notificationAccess = access
            fields.merge(Self.accessFields(access)) { current, _ in current }
            if await notifications.deadManDelivered() {
                // The dead-man notification already told G while the app was not running: it is the one.
                fields["via"] = .string("dead_man")
            } else {
                // The tap may have re-armed while the delivered notifications were read.
                guard policy.state == .needsReArm else { return }
                if let error = await notifications.postReArm() {
                    fields["event"] = .string("notification_failed")
                    fields["error"] = .string(error)
                }
            }
            if fields["error"] == nil {
                snapshot.reArm.markNotified()
                save()
            }
            // The episode can end while the post is under way; nothing may stay on the watch then.
            if policy.state != .needsReArm { notifications.removeReArm() }
            record(.rearm, fields)
        }
    }

    /// A is armed: dormant, tracking or asleep in a zone.
    var isArmedA: Bool {
        policy.mode == .a && (policy.state == .dormant || policy.state == .full || policy.state == .zoneSleep)
    }

    /// While A is armed a dead-man notification waits `deadManDelay` ahead and the running app pushes it
    /// forward. If the app stops running (a watch restart, or watchOS ending it) it fires, and its tap opens the
    /// app, which restarts the location session or re-arms. Otherwise it is withdrawn.
    func refreshDeadMan(at now: Date = Date()) {
        // Until a state file that could not be read is read, the fresh state says nothing about arming.
        guard !stateLoadPending else { return }
        if isArmedA {
            if let last = deadManScheduled, now.timeIntervalSince(last) < Self.deadManRefresh { return }
            deadManScheduled = now
            Task {
                let error = await notifications.scheduleDeadMan(after: Self.deadManDelay)
                let access = await notifications.accessNow()
                notificationAccess = access
                guard let error else { return }
                var fields = Self.accessFields(access)
                fields["type"] = .string("dead_man_not_scheduled")
                fields["error"] = .string(error)
                record(.alert, fields)
            }
        } else if deadManScheduled != nil || !deadManCleared {
            deadManScheduled = nil
            deadManCleared = true
            notifications.cancelDeadMan()
        }
    }

    /// A dead-man notification shown while the app was suspended is false once the app runs again: removed on
    /// every tick outside a re-arm episode (in one it is the episode's notification).
    func removeFalseDeadMan() {
        guard !stateLoadPending, policy.state != .needsReArm else { return }
        notifications.removeDeliveredDeadMan()
    }

    /// At launch: a dead-man notification that fired while the app was not running is recorded. Outside a
    /// re-arm episode the app runs again, so it is removed; in one it stays as the episode's notification.
    func noteDeadManAtLaunch() {
        Task {
            guard await notifications.deadManDelivered() else { return }
            record(.rearm, ["event": .string("dead_man_delivered"), "watch_state": .string(policy.state.rawValue)])
            if policy.state != .needsReArm { notifications.removeDeliveredDeadMan() }
        }
    }

    /// B: the phone went missing while tracking is off. Fires once per absence and never while the
    /// heartbeat is fresh.
    func nudge() {
        guard snapshot.nudge.allow(policy, at: Date()) else { return }
        save()
        let active = appIsActive
        Task {
            let error = await notifications.nudge(appActive: active)
            var fields: [String: DiagnosticsValue] = ["type": .string("nudge")]
            if let error { fields["error"] = .string(error) }
            record(.alert, fields)
        }
    }
}
