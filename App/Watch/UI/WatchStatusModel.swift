import Foundation
import Observation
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

    var status: WatchStatus { WatchStatus(state: tracker.policy.state, mode: tracker.policy.mode) }
    var phoneAbsent: Bool { tracker.policy.phoneAbsent }
    var pendingPoints: Int { tracker.pendingPoints }

    func perform() {
        switch status.control {
        case .start, .arm: tracker.onePress()
        case .reArm: tracker.reArmTapped(via: "app")
        case .stop: tracker.stopPressed()
        }
    }

    /// The complication's tap: one press, which starts tracking under B and arms or re-arms under A.
    func pressFromComplication() {
        guard !status.isTracking, status.state != .dormant else { return }
        tracker.onePress()
    }

    /// Follows the tracker for as long as the app runs: each change of state or counts refreshes the
    /// handover time and the complication.
    func observe() {
        withObservationTracking {
            _ = tracker.policy.state
            _ = tracker.policy.mode
            _ = tracker.pendingPoints
            _ = tracker.unacknowledgedSeqs
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.refresh()
                self?.observe()
            }
        }
    }

    func refresh() {
        noteHandover(unacknowledged: Set(tracker.unacknowledgedSeqs))
        ComplicationMirror.write(status: status)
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
/// suite (the App Group below) and asks WidgetKit to reload.
enum ComplicationMirror {
    static let suite = "group.com.magrathean.trackex.watch"
    static let stateKey = "complication.state"
    static let modeKey = "complication.mode"

    static func write(status: WatchStatus) {
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        let changed = defaults.string(forKey: stateKey) != status.state.rawValue
            || defaults.string(forKey: modeKey) != status.mode.rawValue
        defaults.set(status.state.rawValue, forKey: stateKey)
        defaults.set(status.mode.rawValue, forKey: modeKey)
        if changed { WidgetCenter.shared.reloadAllTimelines() }
    }
}
