import Foundation
import Observation
import TrackexCore
import TrackexWatchSync
import UserNotifications
import WatchKit
import WidgetKit

/// The screen's view of `WatchTracker`: it reads the tracker's state and counts, keeps the time of the last
/// handover (the moment the phone's acknowledgement removed a batch), and mirrors the status for the
/// complication.
@MainActor
@Observable
final class WatchStatusModel {
    static let shared = WatchStatusModel(tracker: .shared)

    private static let handoverKey = "trackex.lastHandover"

    @ObservationIgnored let tracker: WatchTracker
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var ledger: HandoverLedger

    private(set) var lastHandover: Date?

    init(tracker: WatchTracker, defaults: UserDefaults = .standard) {
        self.tracker = tracker
        self.defaults = defaults
        ledger = HandoverLedger(last: defaults.object(forKey: Self.handoverKey) as? Date)
        lastHandover = ledger.last
        // The handover time moves only when the tracker says the phone's acknowledgement deleted batches.
        tracker.onReceipt = { [weak self] deleted in self?.noteReceipt(deleted: deleted) }
    }

    var status: WatchStatus {
        #if DEBUG
        if Self.capturesLocationFailure { return WatchStatus(state: .dormant, blocked: .locationOff) }
        if Self.capturesTracking { return WatchStatus(state: .full) }
        #endif
        let access = tracker.locationAccess
        let blocked = WatchStatus.Blocked(status: access.status, reducedAccuracy: access.reducedAccuracy)
        // Without a location session the watch cannot take over, so it never reads Armed: the screen and the
        // complication show the re-arm state. A blocked permission keeps its own status and fix.
        let state: WatchState = blocked == nil && tracker.needsOpening ? .needsReArm : tracker.policy.state
        return WatchStatus(state: state, blocked: blocked)
    }

    var phoneAbsent: Bool { tracker.policy.phoneAbsent }
    /// The watch tracks after a takeover while the phone is in touch, though not heard from since the takeover.
    var phoneFar: Bool { tracker.policy.isPhoneElsewhere(at: Date()) }
    /// The watch has asked the phone whether it is near and is waiting for the answer.
    var checkingForPhone: Bool { tracker.policy.isTakeoverPending }
    var lastHeard: Date? { tracker.policy.lastHeartbeat }
    /// Every point the phone has not acknowledged: not yet sent, or sent and waiting for the acknowledgement. Nil
    /// until the queue has been read, which can be late or fail: then nothing may be said to be handed over.
    var waitingPoints: Int? { tracker.unacknowledgedPoints }
    /// Accepted fixes a failed write left only in memory, waiting for a storage retry.
    var unsavedPoints: Bool { tracker.recorder.isFailing }

    /// The first caption line: what to fix when blocked, otherwise what the watch knows about the phone.
    var phoneLine: String {
        #if DEBUG
        if Self.capturesLocationFailure { return WatchStatus.Blocked.locationOff.fix }
        if Self.capturesTracking {
            // The watch only tracks while the phone is away, so the picture has to say so.
            return WatchCaption.firstLine(
                status: WatchStatus(state: .full), absent: true, checking: false,
                lastHeard: Date().addingTimeInterval(-15 * 60), far: false)
        }
        #endif
        if status.state == .needsReArm, tracker.needsOpening { return "Open Trackex to resume tracking" }
        if status.control == .arm {
            if tracker.locationAccess.isDenied { return "Allow location in Settings before recording." }
            if tracker.locationAccess.status == "not_determined" {
                return "Allow location to record and notifications for tracking alerts."
            }
            if tracker.notificationAccess?.authorization == "notDetermined" {
                return "Allow alerts for tracking reminders."
            }
        }
        return WatchCaption.firstLine(
            status: status, absent: phoneAbsent, checking: checkingForPhone, lastHeard: lastHeard, far: phoneFar)
    }

    /// The re-arm alert could not be seen, and no location setting has to be fixed first.
    var notificationsOff: Bool {
        #if DEBUG
        if Self.capturesTracking { return false }
        #endif
        return status.blocked == nil
            && NotificationAccess.warns(state: tracker.policy.state, access: tracker.notificationAccess)
    }

    #if DEBUG
    private static var capturesLocationFailure: Bool {
        ProcessInfo.processInfo.arguments.contains("-trackex-design-watch-location-off")
    }

    /// The store picture: the status screen while tracking, which a simulator cannot reach by itself.
    private static var capturesTracking: Bool {
        ProcessInfo.processInfo.arguments.contains("-trackex-design-watch-tracking")
    }
    #endif

    func perform() {
        switch status.control {
        case .arm: tracker.onePress()
        case .reArm: tracker.reArmTapped(via: "app")
        case .stop: tracker.stopPressed()
        }
    }

    /// The complication's tap. The link names the state the face showed; one press (arm or re-arm) happens only
    /// when the watch is still in the state that action belonged to, otherwise the status screen just opens.
    func pressFromComplication(_ url: URL) {
        // The launch that opened the app may not have run its start yet; the stored state is the one from before.
        tracker.start()
        // A stored state not read yet would compare the face with a fresh one and drop the tap.
        guard !tracker.waitsForState(.complication(url)) else { return }
        adoptShiftedBoot()
        let action = ComplicationPress.action(
            shown: ComplicationPress.shownState(in: url), blockedShown: ComplicationPress.blockedShown(in: url),
            current: status.state.rawValue)
        guard action == .press else { return }
        tracker.onePress()
    }

    /// Follows the tracker for as long as the app runs: each change of state or counts refreshes the
    /// handover time and the complication.
    func observe() {
        withObservationTracking {
            _ = tracker.policy.state
            _ = tracker.startedInForeground
            _ = tracker.unacknowledgedPoints
            _ = tracker.recorder.isFailing
            _ = tracker.unacknowledgedSeqs
            _ = tracker.locationAccess
            _ = tracker.notificationAccess
            _ = tracker.policy.phoneAbsent
            _ = tracker.policy.elsewhereSince
            _ = tracker.policy.lastHeartbeat
            _ = tracker.policy.isTakeoverPending
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.mirror()
                self?.observe()
            }
        }
    }

    /// Once per launch, after the tracker's start: mirrors the status and follows up a missing session at once. A
    /// background wake for a phone update can end before the first tick, so the notice must not wait for it. Later
    /// changes only mirror; the ticks follow up again.
    func refresh() {
        mirror()
        guard !tracker.erasing, tracker.eraseCheckpoint?.isPending != true else { return }
        tracker.followMissingSession()
    }

    private func mirror() {
        guard !tracker.erasing, tracker.eraseCheckpoint?.isPending != true else { return }
        adoptShiftedBoot()
        ComplicationMirror.write(status: status, waiting: waitingPoints)
    }

    func clearHandover() {
        ledger.reset()
        lastHandover = nil
        defaults.removeObject(forKey: Self.handoverKey)
    }

    /// The boot time moved by more than the tolerance while this process has been running: that is a clock
    /// correction, not a restart (a restart ends the process). The new boot time is adopted, so the
    /// complication stops showing a re-arm that a tap cannot clear and the next launch records no restart.
    func adoptShiftedBoot(currentBoot: TimeInterval = BootRecord.currentBootTime()) {
        guard !tracker.stateLoadPending, let boot = tracker.snapshot.boot,
              abs(boot.bootTime - currentBoot) > BootRecord.toleranceSeconds else { return }
        let adopted = BootRecord(id: boot.id, bootTime: currentBoot)
        tracker.snapshot.boot = adopted
        BootMirror.write(adopted)
        tracker.save()
        tracker.record(.session, ["event": .string("boot_time_shifted")])
    }

    /// The phone's acknowledgement deleted `deleted` batches: that is a handover. Starting, restoring the
    /// queue, a reset or a context that deleted nothing never reaches here with a count.
    func noteReceipt(deleted: Int, now: Date = Date()) {
        guard !tracker.erasing, ledger.confirm(deleted: deleted, at: now) else { return }
        lastHandover = ledger.last
        defaults.set(now, forKey: Self.handoverKey)
    }
}

/// The location session that a background launch cannot start. When the app ended without a watch restart (an app
/// update, a crash, low memory), the next background launch restores the armed state, but a session only starts in
/// the foreground, so no fix would wake the app for a takeover until the owner opens it.
extension WatchTracker {
    /// The notice was posted and the app has not been opened since; kept across launches, so it is posted once.
    private static let openNoticeKey = "trackex.openNoticePosted"

    /// Armed or tracking, but this process has not been in the foreground to start the location session.
    var needsOpening: Bool { isArmed && !startedInForeground }

    /// The app is in the foreground: a session the background launch could not start begins and the notice goes.
    func startForegroundSession() {
        location.restartSession()
        // A state file not read yet may still bring an armed state, whose session has not started.
        startedInForeground = !stateLoadPending
        if UserDefaults.standard.bool(forKey: Self.openNoticeKey) {
            UserDefaults.standard.removeObject(forKey: Self.openNoticeKey)
            // After a restart the same identifier belongs to the re-arm episode, which removes it itself.
            if policy.state != .needsReArm { notifications.removeReArm() }
        }
        dispatch(.tick)
    }

    /// At launch and on every tick: in the background the owner is asked once to open the app. An armed state that was first
    /// read while the app is open starts its session instead.
    func followMissingSession() {
        guard needsOpening else { return }
        if appIsActive {
            startForegroundSession()
        } else if WKApplication.shared().applicationState == .background {
            postOpenNotice()
        }
    }

    /// Posts the one notice under the re-arm identifier, so it never stands beside a re-arm notification. It names no
    /// episode: its tap only opens the app, which starts the session. A post that fails is tried at a later tick.
    private func postOpenNotice() {
        guard !postingReArm, !UserDefaults.standard.bool(forKey: Self.openNoticeKey) else { return }
        postingReArm = true
        reArmNotice = Task {
            defer {
                postingReArm = false
                reArmNotice = nil
            }
            let access = await notifications.accessNow()
            // The app may be opening by now (a launch posts too): its session starts when it becomes active.
            guard !erasing, needsOpening, access.alertsEnabled,
                  WKApplication.shared().applicationState == .background else { return }
            let content = UNMutableNotificationContent()
            content.title = "Tracking paused"
            content.body = "Open Trackex to resume tracking."
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: WatchNotifications.reArmIdentifier, content: content, trigger: nil)
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                record(.session, ["event": .string("open_notice_failed"), "error": .string("\(error)")])
                return
            }
            // The app can be opened while the post is under way; nothing may stay on the watch then.
            guard needsOpening else { return notifications.removeReArm() }
            UserDefaults.standard.set(true, forKey: Self.openNoticeKey)
            record(.session, ["event": .string("open_notice_posted")])
        }
    }
}

/// The complication runs in its own process, so the app writes what it shows into the shared defaults
/// suite (the App Group below) and asks WidgetKit to reload. `BootMirror` writes the boot time beside these.
enum ComplicationMirror {
    static let suite = "group.com.magrathean.trackex.watch"
    static let stateKey = "complication.state"
    static let blockedKey = "complication.blocked"
    static let waitingKey = "complication.waiting"

    /// The reload happens when the state or the blocked status changes, or the waiting count goes
    /// between none and some; the complication reads the exact count at its next refresh.
    /// `waiting` nil, a queue not read yet, keeps what was last mirrored.
    static func write(status: WatchStatus, waiting: Int?) {
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        let blocked = status.blocked?.mirrored
        let waiting = waiting ?? defaults.integer(forKey: waitingKey)
        let changed = ComplicationReload.needed(
            old: .init(
                state: defaults.string(forKey: stateKey), blocked: defaults.string(forKey: blockedKey),
                waiting: defaults.object(forKey: waitingKey) as? Int ?? 0),
            new: .init(state: status.state.rawValue, blocked: blocked, waiting: waiting))
        defaults.set(status.state.rawValue, forKey: stateKey)
        defaults.removeObject(forKey: "complication.mode")
        defaults.set(waiting, forKey: waitingKey)
        if let blocked { defaults.set(blocked, forKey: blockedKey) } else { defaults.removeObject(forKey: blockedKey) }
        if changed { WidgetCenter.shared.reloadAllTimelines() }
    }
}
