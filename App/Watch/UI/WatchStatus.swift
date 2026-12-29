import Foundation
import TrackexWatchSync

/// What the watch screen shows for a tracker state: glyph, colour role, label, whether tracking is
/// running, and the one control (the watch table in `docs/design/DESIGN.md`). The complication runs in its
/// own process without `TrackexWatchSync`, so `ComplicationState` in the widget repeats this label mapping
/// and the screen's colour mapping over the raw state strings.
struct WatchStatus: Equatable {
    enum Control: Equatable { case arm, reArm, stop }

    /// The state colour, mapped to a design-system token by the view.
    enum Tone: Equatable { case accent, secondary, pending, error }

    /// Why the watch cannot record although it is armed or tracking: one status, with the fix in the caption.
    enum Blocked: Equatable {
        case locationOff, undecided, whileUsing, preciseOff

        /// The blocked status for the watch's location permission (`LocationAccess.status` and
        /// `.reducedAccuracy`): nothing is recorded with location refused or not decided yet; with While Using only (Always
        /// refused) the location session stops once the app is no longer in use, so nothing is recorded
        /// unattended (#155); too coarse a position is dropped with precise location off. While Using wins over
        /// precise off, as on the phone. Arming and re-arming request undetermined access.
        init?(status: String, reducedAccuracy: Bool) {
            if status == "denied" || status == "restricted" {
                self = .locationOff
            } else if status == "not_determined" {
                self = .undecided
            } else if status == "when_in_use" {
                self = .whileUsing
            } else if reducedAccuracy {
                self = .preciseOff
            } else {
                return nil
            }
        }

        var label: String {
            switch self {
            case .locationOff: "Location off"
            case .undecided: "Location not set"
            case .whileUsing: "Location limited"
            case .preciseOff: "Precise off"
            }
        }

        /// What the owner has to do, in the watch's own words.
        var fix: String {
            switch self {
            case .locationOff: "Allow location in Settings"
            case .undecided: "Allow location to record"
            case .whileUsing: "Choose Always for background tracking"
            case .preciseOff: "Turn on Precise Location"
            }
        }

        /// The value mirrored to the complication.
        var mirrored: String {
            switch self {
            case .locationOff: "location-off"
            case .undecided: "location-undecided"
            case .whileUsing: "while-using"
            case .preciseOff: "precise-off"
            }
        }
    }

    let state: WatchState
    /// Set only while the watch is armed or tracking: those are the states that promise a recording.
    var blocked: Blocked?

    init(state: WatchState, blocked: Blocked? = nil) {
        self.state = state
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
        // Not "Re-arm": the button under it says that.
        case .needsReArm: "Paused"
        case .stopped: "Stopped"
        case .idle: "Tracking off"
        }
    }

    /// The label broken at the space nearest its middle, for a screen too narrow for it on one line beside the
    /// glyph ("Tracking" / "off", "Location" / "off"); one line for a single word.
    var labelLines: [String] {
        let text = label
        let spaces = text.indices.filter { text[$0] == " " }
        let middle = text.count / 2
        guard let cut = spaces.min(by: {
            abs(text.distance(from: text.startIndex, to: $0) - middle)
                < abs(text.distance(from: text.startIndex, to: $1) - middle)
        }) else { return [text] }
        return [String(text[..<cut]), String(text[text.index(after: cut)...])]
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
        case .idle: "location.slash"
        }
    }

    var tone: Tone {
        if blocked != nil { return .error }
        return switch state {
        case .full, .zoneSleep: .accent
        case .dormant, .stopped: .secondary
        case .needsReArm: .error
        case .idle: .pending
        }
    }

    var isTracking: Bool { state == .full || state == .zoneSleep }

    var control: Control {
        switch state {
        case .full, .zoneSleep, .dormant: .stop
        case .needsReArm: .reArm
        default: .arm
        }
    }

    var controlTitle: String {
        switch control {
        case .arm: Self.turnOnTracking
        case .reArm: "Re-arm"
        case .stop: "Stop"
        }
    }

    /// The one name for arming tracking: the button, VoiceOver and the Action button shortcut all say it.
    static let turnOnTracking = "Turn On Tracking"

    /// What VoiceOver says for the control, which the title may shorten at large text sizes.
    var controlAccessibilityLabel: String {
        switch control {
        case .arm: Self.turnOnTracking
        case .reArm: "Re-arm tracking"
        case .stop: "Stop tracking"
        }
    }
}

/// The watch's notification permission as short strings for the diagnostics (`authorization`: "authorized",
/// "provisional", "denied", "notDetermined", "ephemeral" or "unknown"; `alert`: "enabled", "disabled" or
/// "notSupported"). Turning Trackex off in the iPhone Watch app leaves `add` succeeding silently, so the
/// screen warns when alerts could not be seen.
struct NotificationAccess: Equatable {
    let authorization: String
    let alert: String

    /// Whether a posted alert can appear: authorised (provisionally too) with the alert setting enabled.
    var alertsEnabled: Bool {
        (authorization == "authorized" || authorization == "provisional") && alert == "enabled"
    }

    /// The notifications warning (`WatchCaption.allowNotifications`) applies while armed or waiting to be re-armed and alerts are off.
    /// Nothing is claimed before the setting has been read (`access` nil).
    static func warns(state: WatchState, access: NotificationAccess?) -> Bool {
        guard let access else { return false }
        let armed = state == .dormant || state == .full || state == .zoneSleep || state == .needsReArm
        return armed && !access.alertsEnabled
    }
}

/// When the phone last accepted data from the watch. Only a confirmed receipt moves it: an acknowledgement that
/// deleted batches. A cold start, a restored queue (its sequences appearing), a policy-only context, a repeated
/// acknowledgement (it deletes nothing) and a reset (`reset`) never create or advance a time.
struct HandoverLedger: Equatable {
    private(set) var last: Date?

    init(last: Date? = nil) { self.last = last }

    /// True when the receipt was confirmed and the time moved. Never moves it backwards.
    @discardableResult
    mutating func confirm(deleted: Int, at now: Date) -> Bool {
        guard deleted > 0 else { return false }
        if let last, last > now { return false }
        last = now
        return true
    }

    mutating func reset() { last = nil }
}

/// The screen's one caption: two short lines carrying phone presence, the points waiting and the last
/// handover ("Phone is elsewhere" / "312 waiting · last 10:42", "All handed over · 10:42"; no line
/// until there is a handover to report). Each line claims only what the watch knows.
enum WatchCaption {
    /// What the watch knows about the phone. "Phone is elsewhere" when the watch tracks after a takeover and the
    /// phone is in touch again but not heard from since the takeover (`far`); "Phone left behind" while the
    /// watch is tracking because of it (with the phone out of touch); with no word from the phone while the
    /// watch is not tracking, the phone may well be in the next room with its app paused, so the line says when
    /// the watch last heard from it.
    static func phone(
        status: WatchStatus, absent: Bool, checking: Bool, lastHeard: Date?, far: Bool = false, now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if far, status.isTracking { return "Phone is elsewhere" }
        if absent, status.isTracking { return "Phone left behind" }
        if checking { return "Checking for phone" }
        if absent, let lastHeard { return "Not heard from phone since \(time(lastHeard, now: now, calendar: calendar))" }
        if absent || lastHeard == nil { return "Not heard from phone" }
        return "Phone with you"
    }

    /// The first line: the fix when the watch is blocked, the restart while it waits to be re-armed, otherwise what
    /// it knows about the phone.
    static func firstLine(
        status: WatchStatus, absent: Bool, checking: Bool, lastHeard: Date?, far: Bool = false,
        now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        if let blocked = status.blocked { return blocked.fix }
        if status.state == .needsReArm { return "Watch restarted. Not tracking." }
        return phone(
            status: status, absent: absent, checking: checking, lastHeard: lastHeard, far: far, now: now,
            calendar: calendar)
    }

    /// `waiting` counts every point the phone has not acknowledged, whether or not it has been sent yet. `unsaved`:
    /// a failed write left recent fixes only in memory, so nothing may claim they were handed over. Nil when there
    /// is nothing to report yet (nothing waiting, never handed over): "Never handed over" read as a fault. Nil also
    /// while `waiting` is unknown, because the queue has not been read.
    static func handover(
        waiting: Int?, unsaved: Bool = false, last: Date?, now: Date = Date(), calendar: Calendar = .current
    ) -> String? {
        let when = last.map { time($0, now: now, calendar: calendar) }
        if unsaved { return "Recent points not saved yet" }
        guard let waiting else { return nil }
        if waiting > 0 {
            let count = waiting.formatted()
            guard let when else { return "\(count) waiting · none handed over" }
            return "\(count) waiting · last \(when)"
        }
        guard let when else { return nil }
        return "All handed over · \(when)"
    }

    /// The caption's lines in order of weight: a save failure leads, so it stays on the first screen of the
    /// smallest wrist before the phone line and the receipt. With `notificationsOff` (the re-arm alert could not be
    /// seen) the second line says so, unless points wait: only the receipt gives way, and there is no third line.
    static func lines(
        phone: String, handover: String?, unsaved: Bool, waiting: Int? = 0, notificationsOff: Bool = false
    ) -> [String] {
        if unsaved, let handover { return [handover, phone] }
        if notificationsOff, (waiting ?? 0) == 0 { return [phone, allowNotifications] }
        return [phone, handover].compactMap { $0 }
    }

    static let allowNotifications = "Allow notifications in Settings"

    /// The time of day for a moment today, otherwise the day and month.
    static func time(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}
