import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync

/// Arming under A (arm, the single re-arm notification after a restart and its tap) and the press and nudge
/// under B.
extension WatchTracker {
    /// One press from the Action button or the complication: B starts full tracking; A arms, or re-arms
    /// after a restart.
    func onePress() {
        start()
        switch (policy.mode, policy.state) {
        case (.a, .needsReArm): reArmTapped(via: "press")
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

    /// Posts the episode's one re-arm notification if it is still owed (it failed or the process ended
    /// before it was posted); nothing while one is being posted or once it has been.
    func postOwedReArmNotification() {
        guard snapshot.reArm.owesNotification, policy.state == .needsReArm, !postingReArm else { return }
        postingReArm = true
        Task {
            let error = await notifications.postReArm()
            postingReArm = false
            var fields: [String: DiagnosticsValue] = ["event": .string("notification_posted")]
            if let error {
                fields["event"] = .string("notification_failed")
                fields["error"] = .string(error)
            } else {
                snapshot.reArm.markNotified()
                save()
            }
            record(.rearm, fields)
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
