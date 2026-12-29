import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Arming, restart notifications and separate active recording checks.
extension WatchTracker {
    /// How far ahead the check sits while the Watch is actively recording outside a privacy zone.
    static let deadManDelay: TimeInterval = 60 * 60

    /// One press from the Action button, the complication or the status screen: arms tracking, or re-arms it
    /// after a restart; already armed, a success haptic shows the press counted and nothing changes.
    func onePress() {
        start()
        guard !erasing, eraseCheckpoint?.isPending != true, !waitsForState(.press) else { return }
        switch policy.state {
        case .needsReArm: reArmTapped(via: "press")
        case .dormant, .full, .zoneSleep: WKInterfaceDevice.current().play(.success)
        default:
            requestRecordingPermissions()
            motion.start()
            dispatch(.arm, reason: "arm")
        }
    }

    func stopPressed() {
        guard !erasing, eraseCheckpoint?.isPending != true, !waitsForState(.stop) else { return }
        dispatch(.stopPressed, reason: "stopped")
    }

    /// The tap on the re-arm notification of one episode; an ended episode's notification does nothing.
    func reArmNoticeTapped(_ episodeID: String) {
        guard !erasing, eraseCheckpoint?.isPending != true, !waitsForState(.reArmNotice(episodeID: episodeID)),
              snapshot.reArm.notificationID == episodeID, policy.state == .needsReArm else { return }
        reArmTapped()
    }

    private func requestRecordingPermissions() {
        guard !Self.skipsPermissionPrompts else { return }
        location.requestAuthorization()
        Task {
            let access = await notifications.accessNow()
            if access.authorization == "notDetermined" {
                notifications.requestAuthorization()
            }
        }
    }

    /// The re-arm notification's tap, or a press while `needs-re-arm` is set: tracking is armed again.
    func reArmTapped(via: String = "notification") {
        start()
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        requestRecordingPermissions()
        motion.start()
        record(.rearm, ["event": .string("tapped"), "via": .string(via)])
        dispatch(.reArmTapped, reason: "rearm")
    }

    /// Reads the watch notification permission and logs a `notification_access` line when it differs from the
    /// last read (so once per launch, and again if G changes it). The status screen warns from it.
    func refreshNotificationAccess() {
        Task {
            let access = await notifications.accessNow()
            if access.alertsEnabled { postOwedReArmNotification() }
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

    func followReArm(from before: WatchTrackingPolicy) {
        var reArm = snapshot.reArm
        reArm.follow(policy.state)
        if reArm != snapshot.reArm { snapshot.reArm = reArm }
        if before.state == .needsReArm, policy.state != .needsReArm { notifications.removeReArm() }
    }

    /// Posts the episode's one re-arm notification if it is still owed (it failed or the process ended
    /// before it was posted); nothing while one is being posted or once it has been.
    func postOwedReArmNotification() {
        guard snapshot.reArm.owesNotification, policy.state == .needsReArm, !postingReArm else { return }
        postingReArm = true
        reArmNotice = Task {
            let episodeID = snapshot.reArm.notificationID
            defer {
                postingReArm = false
                reArmNotice = nil
                if snapshot.reArm.notificationID != episodeID { postOwedReArmNotification() }
            }
            var fields: [String: DiagnosticsValue] = ["event": .string("notification_posted")]
            // Posting succeeds with alerts off, so the setting is logged beside the result.
            let access = await notifications.accessNow()
            notificationAccess = access
            fields.merge(Self.accessFields(access)) { current, _ in current }
            guard access.alertsEnabled, let episodeID, snapshot.reArm.notificationID == episodeID,
                  policy.state == .needsReArm else { return }
            if let error = await notifications.postReArm(episodeID: episodeID) {
                fields["event"] = .string("notification_failed")
                fields["error"] = .string(error)
            }
            if fields["error"] == nil, policy.state == .needsReArm, snapshot.reArm.notificationID == episodeID {
                snapshot.reArm.markNotified()
                save()
            }
            // The episode can end while the post is under way; nothing may stay on the watch then.
            if policy.state != .needsReArm || snapshot.reArm.notificationID != episodeID { notifications.removeReArm() }
            record(.rearm, fields)
        }
    }

    /// The boot this process runs in, as mirrored for the complication.
    var bootTime: TimeInterval? { snapshot.boot?.bootTime }

    /// Armed: dormant, tracking or asleep in a zone.
    var isArmed: Bool {
        policy.state == .dormant || policy.state == .full || policy.state == .zoneSleep
    }

    /// Check on an interrupted recording. Dormant or zone-sleeping watches can go hours without app execution.
    /// Keep notification changes ordered so leaving a recording withdraws even a schedule still in flight.
    /// `RecordingCheck` decides: a tick alone neither moves nor withdraws the check of an interrupted recording.
    func refreshDeadMan(at now: Date = Date()) {
        // Until a state file that could not be read is read, the fresh state says nothing about arming.
        guard !stateLoadPending else { return }
        switch recordingCheck.step(recording: policy.needsRecordingCheck, opened: startedInForeground, at: now) {
        case .leave:
            return
        case .schedule:
            let previous = recordingCheckUpdate
            recordingCheckUpdate = Task {
                await previous?.value
                guard recordingCheck.scheduled == now else { return }
                let error = await notifications.scheduleDeadMan(after: Self.deadManDelay)
                let access = await notifications.accessNow()
                notificationAccess = access
                guard let error else { return }
                var fields = Self.accessFields(access)
                fields["type"] = .string("dead_man_not_scheduled")
                fields["error"] = .string(error)
                record(.alert, fields)
            }
        case .withdraw:
            let previous = recordingCheckUpdate
            recordingCheckUpdate = Task {
                await previous?.value
                notifications.cancelDeadMan()
            }
        }
    }

    /// A dead-man notification shown while the app was suspended is false once the app runs again: removed on
    /// every tick outside a re-arm episode (in one it is the episode's notification). It is not false while the
    /// recording this launch found may have been interrupted.
    func removeFalseDeadMan() {
        guard !stateLoadPending, policy.state != .needsReArm,
              !recordingCheck.mayBeInterrupted(recording: policy.needsRecordingCheck, opened: startedInForeground)
        else { return }
        notifications.removeDeliveredDeadMan()
    }

    /// At launch: a dead-man notification that fired while the app was not running is recorded. Outside a
    /// re-arm episode and an interrupted recording the app runs again, so it is removed (`removeFalseDeadMan`).
    func noteDeadManAtLaunch() {
        Task {
            guard await notifications.deadManDelivered() else { return }
            record(.rearm, ["event": .string("dead_man_delivered"), "watch_state": .string(policy.state.rawValue)])
            removeFalseDeadMan()
        }
    }

}
