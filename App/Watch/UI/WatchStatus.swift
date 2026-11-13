import Foundation
import TrackexWatchSync

/// What the watch screen shows for a tracker state: glyph, colour role, label, whether tracking is
/// running, and the one control (the watch table in `docs/design/DESIGN.md`). The complication runs in its
/// own process without `TrackexWatchSync`, so `ComplicationState` in the widget repeats this label mapping
/// and the screen's colour mapping over the raw state strings.
struct WatchStatus: Equatable {
    enum Control: Equatable { case start, arm, reArm, stop }

    /// The state colour, mapped to a design-system token by the view.
    enum Tone: Equatable { case accent, secondary, pending, error }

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

    /// SF Symbol whose shape carries the state, so it still reads in Wayfinder's red night mode.
    var glyph: String {
        switch state {
        case .full: "location.fill"
        case .zoneSleep: "moon.fill"
        case .dormant: "location"
        case .needsReArm: "exclamationmark.circle.fill"
        case .stopped: "location.slash"
        case .idle: mode == .a ? "location.slash" : "location"
        }
    }

    var tone: Tone {
        switch state {
        case .full, .zoneSleep: .accent
        case .dormant, .stopped: .secondary
        case .needsReArm: .error
        case .idle: mode == .a ? .pending : .secondary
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

/// The screen's one caption: two short lines carrying phone presence, the points waiting and the last
/// handover ("Phone left behind" / "312 waiting · last 10:42", "All handed over · 10:42", "Never handed
/// over").
enum WatchCaption {
    static func phone(absent: Bool) -> String { absent ? "Phone left behind" : "Phone with you" }

    static func handover(waiting: Int, last: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        let when = last.map { time($0, now: now, calendar: calendar) }
        if waiting > 0 {
            let count = waiting.formatted()
            guard let when else { return "\(count) waiting · none handed over" }
            return "\(count) waiting · last \(when)"
        }
        guard let when else { return "Never handed over" }
        return "All handed over · \(when)"
    }

    /// The time of day for a handover today, otherwise the day and month.
    static func time(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}
