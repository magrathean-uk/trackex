import Foundation
import Observation
import TrackexCore
import TrackexWatchSync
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
    @ObservationIgnored private var knownUnacknowledged: Set<Int>?

    private(set) var lastHandover: Date?

    init(tracker: WatchTracker, defaults: UserDefaults = .standard) {
        self.tracker = tracker
        self.defaults = defaults
        lastHandover = defaults.object(forKey: Self.handoverKey) as? Date
    }

    var status: WatchStatus {
        #if DEBUG
        if Self.capturesLocationFailure { return WatchStatus(state: .dormant, blocked: .locationOff) }
        if Self.capturesTracking { return WatchStatus(state: .full) }
        #endif
        let access = tracker.locationAccess
        return WatchStatus(
            state: tracker.policy.state,
            blocked: WatchStatus.Blocked(status: access.status, reducedAccuracy: access.reducedAccuracy))
    }

    var phoneAbsent: Bool { tracker.policy.phoneAbsent }
    /// The watch tracks after a takeover while the phone is in touch, though not heard from since the takeover.
    var phoneFar: Bool { tracker.policy.isPhoneElsewhere(at: Date()) }
    /// The watch has asked the phone whether it is near and is waiting for the answer.
    var checkingForPhone: Bool { tracker.policy.isTakeoverPending }
    var lastHeard: Date? { tracker.policy.lastHeartbeat }
    /// Every point the phone has not acknowledged: not yet sent, or sent and waiting for the acknowledgement.
    var waitingPoints: Int { tracker.unacknowledgedPoints }
    /// Accepted fixes a failed write left only in memory, waiting for a storage retry.
    var unsavedPoints: Bool { tracker.persistFailing }

    /// The first caption line: what to fix when blocked, otherwise what the watch knows about the phone.
    var phoneLine: String {
        #if DEBUG
        if Self.capturesLocationFailure { return WatchStatus.Blocked.locationOff.fix }
        if Self.capturesTracking {
            return WatchCaption.firstLine(
                status: WatchStatus(state: .full), absent: false, checking: false, lastHeard: Date(), far: false,
                notificationsOff: false)
        }
        #endif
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
            status: status, absent: phoneAbsent, checking: checkingForPhone, lastHeard: lastHeard, far: phoneFar,
            notificationsOff: NotificationAccess.warns(
                state: tracker.policy.state, access: tracker.notificationAccess))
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

    /// The complication's tap: one press, which arms or re-arms.
    func pressFromComplication() {
        // The launch that opened the app may not have run its start yet; the stored state is the one from before.
        tracker.start()
        adoptShiftedBoot()
        guard !status.isTracking, status.state != .dormant else { return }
        tracker.onePress()
    }

    /// Follows the tracker for as long as the app runs: each change of state or counts refreshes the
    /// handover time and the complication.
    func observe() {
        withObservationTracking {
            _ = tracker.policy.state
            _ = tracker.unacknowledgedPoints
            _ = tracker.persistFailing
            _ = tracker.unacknowledgedSeqs
            _ = tracker.locationAccess
            _ = tracker.notificationAccess
            _ = tracker.policy.phoneAbsent
            _ = tracker.policy.elsewhereSince
            _ = tracker.policy.lastHeartbeat
            _ = tracker.policy.isTakeoverPending
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.refresh()
                self?.observe()
            }
        }
    }

    func refresh() {
        guard !tracker.erasing, tracker.eraseCheckpoint?.isPending != true else { return }
        adoptShiftedBoot()
        noteHandover(unacknowledged: Set(tracker.unacknowledgedSeqs))
        ComplicationMirror.write(status: status, waiting: waitingPoints)
    }

    func clearHandover() {
        knownUnacknowledged = nil
        lastHandover = nil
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

    /// A batch that left the unacknowledged set was acknowledged by the phone: that is a handover.
    func noteHandover(unacknowledged: Set<Int>, now: Date = Date()) {
        defer { knownUnacknowledged = unacknowledged }
        guard let known = knownUnacknowledged, !known.subtracting(unacknowledged).isEmpty else { return }
        lastHandover = now
        defaults.set(now, forKey: Self.handoverKey)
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
    static func write(status: WatchStatus, waiting: Int = 0) {
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        let blocked = status.blocked?.mirrored
        let wasWaiting = (defaults.object(forKey: waitingKey) as? Int ?? 0) > 0
        let changed = defaults.string(forKey: stateKey) != status.state.rawValue
            || defaults.string(forKey: blockedKey) != blocked
            || wasWaiting != (waiting > 0)
        defaults.set(status.state.rawValue, forKey: stateKey)
        defaults.removeObject(forKey: "complication.mode")
        defaults.set(waiting, forKey: waitingKey)
        if let blocked { defaults.set(blocked, forKey: blockedKey) } else { defaults.removeObject(forKey: blockedKey) }
        if changed { WidgetCenter.shared.reloadAllTimelines() }
    }
}
