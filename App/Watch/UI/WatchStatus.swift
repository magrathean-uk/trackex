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

    /// Why the watch cannot record although it is armed or tracking: one status, with the fix in the caption.
    enum Blocked: Equatable {
        case locationOff, preciseOff

        /// The blocked status for the watch's location permission (`LocationAccess.status` and
        /// `.reducedAccuracy`): nothing is recorded with location refused, and too coarse a position is dropped
        /// with precise location off. Not allowing location yet (`not_determined`) is not blocked: the app asks
        /// when it opens.
        init?(status: String, reducedAccuracy: Bool) {
            if status == "denied" || status == "restricted" {
                self = .locationOff
            } else if reducedAccuracy {
                self = .preciseOff
            } else {
                return nil
            }
        }

        var label: String { self == .locationOff ? "Location off" : "Precise off" }

        /// What the owner has to do, in the watch's own words.
        var fix: String { self == .locationOff ? "Allow location in Settings" : "Turn on Precise Location" }

        /// The value mirrored to the complication.
        var mirrored: String { self == .locationOff ? "location-off" : "precise-off" }
    }

    let state: WatchState
    let mode: WatchMode
    /// Set only while the watch is armed or tracking: those are the states that promise a recording.
    var blocked: Blocked?

    init(state: WatchState, mode: WatchMode, blocked: Blocked? = nil) {
        self.state = state
        self.mode = mode
        self.blocked = Self.promisesRecording(state) ? blocked : nil
    }

    private static func promisesRecording(_ state: WatchState) -> Bool {
        state == .dormant || state == .full || state == .zoneSleep
    }

    var label: String {
        if let blocked { return blocked.label }
        return switch state {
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
        if blocked != nil { return "location.slash" }
        return switch state {
        case .full: "location.fill"
        case .zoneSleep: "moon.fill"
        case .dormant: "location"
        case .needsReArm: "exclamationmark.circle.fill"
        case .stopped: "location.slash"
        case .idle: mode == .a ? "location.slash" : "location"
        }
    }

    var tone: Tone {
        if blocked != nil { return .error }
        return switch state {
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
        case .start, .arm: Self.turnOnTracking
        case .reArm: "Re-arm"
        case .stop: "Stop"
        }
    }

    /// The one name for starting or arming tracking: the button, VoiceOver, the Action button shortcut and the
    /// nudge notification all say it.
    static let turnOnTracking = "Turn on tracking"

    /// What VoiceOver says for the control, which the title may shorten at large text sizes.
    var controlAccessibilityLabel: String {
        switch control {
        case .start, .arm: Self.turnOnTracking
        case .reArm: "Re-arm tracking"
        case .stop: "Stop tracking"
        }
    }

    /// The complication's line: the state, or "re-arm" after a restart under A.
    var complicationText: String { label }
}

/// The watch's notification permission as short strings for the diagnostics (`authorization`: "authorized",
/// "provisional", "denied", "notDetermined", "ephemeral" or "unknown"; `alert`: "enabled", "disabled" or
/// "notSupported"). Turning Trackex off in the iPhone Watch app leaves `add` succeeding silently, so the
/// screen warns when alerts could not be seen.
struct NotificationAccess: Equatable {
    let authorization: String
    let alert: String

    /// Whether a posted alert can appear: authorised (provisionally too) and the alert setting not disabled.
    var alertsEnabled: Bool {
        (authorization == "authorized" || authorization == "provisional") && alert != "disabled"
    }

    /// The "Notifications off" warning applies while A is armed or waiting to be re-armed and alerts are off.
    /// Nothing is claimed before the setting has been read (`access` nil).
    static func warns(mode: WatchMode, state: WatchState, access: NotificationAccess?) -> Bool {
        guard let access, mode == .a else { return false }
        let armed = state == .dormant || state == .full || state == .zoneSleep || state == .needsReArm
        return armed && !access.alertsEnabled
    }
}

/// The screen's one caption: two short lines carrying phone presence, the points waiting and the last
/// handover ("Phone is elsewhere" / "312 waiting · last 10:42", "All handed over · 10:42", "Never handed
/// over"). Each line claims only what the watch knows.
enum WatchCaption {
    /// What the watch knows about the phone. "Phone is elsewhere" when the watch tracks after a takeover and the
    /// phone is in touch again but not heard from since the takeover (`far`); "Phone left behind" while the
    /// watch is tracking because of it (A, with the phone out of touch); with no word from the phone while the
    /// watch is not tracking, the phone may well be in the next room with its app paused, so the line says when
    /// the watch last heard from it.
    static func phone(
        status: WatchStatus, absent: Bool, checking: Bool, lastHeard: Date?, far: Bool = false, now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if far, status.mode == .a, status.isTracking { return "Phone is elsewhere" }
        if absent, status.mode == .a, status.isTracking { return "Phone left behind" }
        if checking { return "Checking for phone" }
        if absent, let lastHeard { return "No word from phone since \(time(lastHeard, now: now, calendar: calendar))" }
        if absent || lastHeard == nil { return "No word from phone" }
        return "Phone with you"
    }

    /// The first line: the fix when the watch is blocked, then "Notifications off" when the re-arm alert could not
    /// be seen, otherwise what it knows about the phone.
    static func firstLine(
        status: WatchStatus, absent: Bool, checking: Bool, lastHeard: Date?, far: Bool = false,
        notificationsOff: Bool = false, now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        if let blocked = status.blocked { return blocked.fix }
        if notificationsOff { return "Notifications off" }
        return phone(
            status: status, absent: absent, checking: checking, lastHeard: lastHeard, far: far, now: now,
            calendar: calendar)
    }

    /// `waiting` counts every point the phone has not acknowledged, whether or not it has been sent yet.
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

    /// The time of day for a moment today, otherwise the day and month.
    static func time(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}
