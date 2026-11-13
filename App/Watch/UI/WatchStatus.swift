import Foundation
import TrackexWatchSync

/// What the watch screen shows for a tracker state: a label, whether tracking is running, and the one
/// control. The complication runs in its own process without `TrackexWatchSync`, so `ComplicationState`
/// in the widget repeats this label mapping and the screen's colour mapping over the raw state strings.
struct WatchStatus: Equatable {
    enum Control: Equatable { case start, arm, reArm, stop }

    let state: WatchState
    let mode: WatchMode

    var label: String {
        switch state {
        case .full: "Tracking"
        case .zoneSleep: "In a zone"
        case .dormant: "Armed"
        case .needsReArm: "Re-arm"
        case .stopped: "Stopped"
        case .idle: mode == .a ? "Not armed" : "Idle"
        }
    }

    var isTracking: Bool { state == .full || state == .zoneSleep }

    var control: Control {
        switch (state, mode) {
        case (.full, _), (.zoneSleep, _), (.dormant, _): .stop
        case (.needsReArm, _): .reArm
        case (_, .a): .arm
        case (_, .b): .start
        }
    }

    var controlTitle: String {
        switch control {
        case .start: "Start"
        case .arm: "Arm"
        case .reArm: "Re-arm"
        case .stop: "Stop"
        }
    }

    /// The complication's line: the state, or "re-arm" after a restart under A.
    var complicationText: String { state == .needsReArm ? "Re-arm" : label }
}

/// "Last handover" wording shared by the screen.
enum HandoverText {
    static func describe(_ date: Date?) -> String {
        guard let date else { return "Never" }
        return date.formatted(.relative(presentation: .named))
    }
}
