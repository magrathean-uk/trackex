import Foundation

/// What the app mirrors into the shared defaults suite (`ComplicationMirror` in the app writes the keys), and the
/// words, glyph and tap link the complication builds from it. Foundation only, so the host tests compile it
/// too; the colours are in `ComplicationViews.swift`.
struct ComplicationState: Equatable {
    static let suite = "group.com.magrathean.trackex.watch"

    /// The mirrored `WatchState` raw value, or `unavailable` when the app has mirrored nothing readable.
    var state: String
    /// `location-off`, `location-undecided`, `while-using` or `precise-off` while the watch is armed or tracking but cannot record.
    var blocked: String?
    /// Points the phone has not acknowledged yet, as of the last mirror. The face never shows the number: it
    /// is not refreshed per point, so only whether any wait is shown.
    var waiting = 0

    /// No readable mirror: before the app has run, before the first unlock after a restart (the shared defaults
    /// cannot be read) or after a reset. It says nothing about tracking, which is not the same as Tracking off.
    static let unavailable = ComplicationState(state: "unavailable")

    /// Kept for the callers that name the unreadable case.
    static var placeholder: ComplicationState { .unavailable }

    var isUnavailable: Bool { state == Self.unavailable.state }

    /// The states the app mirrors; anything else is read as unavailable rather than as idle.
    private static let known: Set<String> = ["idle", "dormant", "full", "zone-sleep", "needs-re-arm", "stopped"]

    static func load(currentBoot: TimeInterval = ComplicationRestart.currentBootTime()) -> ComplicationState {
        guard let defaults = UserDefaults(suiteName: suite) else { return .unavailable }
        return read(
            state: defaults.string(forKey: "complication.state"), blocked: defaults.string(forKey: "complication.blocked"),
            waiting: defaults.integer(forKey: "complication.waiting"),
            storedBoot: defaults.object(forKey: "complication.bootTime") as? Double, currentBoot: currentBoot)
    }

    /// The face for the mirrored values: a missing or unknown state is unavailable, a restart since the mirror
    /// turns an armed state into the re-arm one.
    static func read(
        state: String?, blocked: String? = nil, waiting: Int = 0, storedBoot: TimeInterval? = nil, currentBoot: TimeInterval
    ) -> ComplicationState {
        guard let state, known.contains(state) else { return .unavailable }
        switch ComplicationRestart.outcome(state: state, storedBoot: storedBoot, currentBoot: currentBoot) {
        case .reArm: return ComplicationState(state: "needs-re-arm")
        case .unchanged: break
        }
        return ComplicationState(state: state, blocked: blocked, waiting: waiting)
    }

    /// The blocked cause only counts while the watch is armed or tracking, as on the watch screen.
    var activeBlock: String? { ComplicationRestart.isArmed(state: state) ? blocked : nil }

    var text: String {
        switch activeBlock {
        case "location-off": return "Location off"
        case "location-undecided": return "Location not set"
        case "while-using": return "Location limited"
        case "precise-off": return "Precise off"
        default: break
        }
        return switch state {
        case "full": "Tracking"
        case "zone-sleep": "In a zone"
        case "dormant": "Armed"
        case "needs-re-arm": "Re-arm"
        case "stopped": "Stopped"
        case "idle": "Tracking off"
        default: "Status unknown"
        }
    }

    /// The corner label, short enough to follow the bezel: always the state, never a count. Something to fix or
    /// re-arm comes first.
    var cornerText: String {
        switch activeBlock {
        case "location-off": return "Location off"
        case "location-undecided": return "Not set"
        case "while-using": return "Limited"
        case "precise-off": return "Precise off"
        default: break
        }
        return switch state {
        case "zone-sleep": "Zone"
        case "idle": "Off"
        case "unavailable": "Unknown"
        default: text
        }
    }

    /// The rectangular family's second line: what to fix, the way back after a restart, that points wait, or
    /// that the app has to be opened to say anything.
    var hint: String? {
        switch activeBlock {
        case "location-off": return "Allow location in Settings"
        case "location-undecided": return "Allow location to record"
        case "while-using": return "Choose Always"
        case "precise-off": return "Turn on Precise Location"
        default: break
        }
        if isUnavailable { return "Open Trackex to check" }
        if state == "needs-re-arm" { return "Tap to restore tracking" }
        return waiting > 0 ? "Points waiting" : nil
    }

    /// The same SF Symbol as `WatchStatus.glyph` on the watch screen: its shape carries the state, so the
    /// complication still reads in Wayfinder's red night mode or a tinted face. Unknown is a question mark.
    var glyph: String {
        if activeBlock != nil { return "location.slash" }
        return switch state {
        case "full": "location.fill"
        case "zone-sleep": "moon.fill"
        case "dormant": "location"
        case "needs-re-arm": "exclamationmark.circle.fill"
        case "unavailable": "questionmark.circle"
        default: "location.slash"
        }
    }

    /// The link the face carries: it names the state the face showed, so the app can tell a tap on an old face.
    var link: URL? { ComplicationPress.url(shown: self) }
}

/// The complication's tap. The link carries the state the face showed; the app reads it again at launch against
/// the state it has now, so an old face can never arm.
enum ComplicationPress {
    static let scheme = "trackex"
    static let host = "press"

    /// What the tap does.
    enum Action: Equatable {
        /// Arm or re-arm: the face offered it and the watch is still in that state.
        case press
        /// Nothing to change: open the status screen.
        case openStatus
    }

    static func url(shown: ComplicationState) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        var items = [URLQueryItem(name: "shown", value: shown.state)]
        if shown.blocked != nil { items.append(URLQueryItem(name: "blocked", value: "1")) }
        parts.queryItems = items
        return parts.url
    }

    static func shownState(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "shown" }?.value
    }

    static func blockedShown(in url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "blocked" } == true
    }

    /// One press only when the face offered an action (Tracking off, Stopped or Re-arm) and the watch is still
    /// in the state that action belongs to. An unreadable or unlabelled face, a blocked or active one, or one
    /// the watch has since left only opens the status screen.
    static func action(shown: String?, blockedShown: Bool = false, current: String) -> Action {
        guard let shown, !blockedShown else { return .openStatus }
        switch shown {
        case "idle", "stopped":
            return current == "idle" || current == "stopped" ? .press : .openStatus
        case "needs-re-arm":
            return current == "needs-re-arm" ? .press : .openStatus
        default:
            return .openStatus
        }
    }
}

/// When the complication's timeline is reloaded: for a change of state or blocked cause, or the waiting count
/// going between none and some, never for each point.
enum ComplicationReload {
    /// What the complication last showed, or is about to: the state, the blocked cause and the waiting count.
    struct Reading: Equatable {
        var state: String?
        var blocked: String?
        var waiting: Int
    }

    static func needed(old: Reading, new: Reading) -> Bool {
        old.state != new.state || old.blocked != new.blocked || (old.waiting > 0) != (new.waiting > 0)
    }
}
