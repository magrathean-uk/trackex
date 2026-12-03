import SwiftUI
import TrackexUI
import WidgetKit

/// The complication leads with the state glyph (the watch screen's glyph and colour) and opens the app through
/// `trackex://press`. The app takes that as one press, so a single tap arms or re-arms tracking.
/// A location session has to begin in the foreground, so the tap opens the app.
enum TrackexComplicationLink {
    static let press = URL(string: "trackex://press")
}

/// What the app mirrors into the shared defaults suite (`ComplicationMirror` in the app writes the keys).
struct ComplicationState: Equatable {
    static let suite = "group.com.magrathean.trackex.watch"

    var state: String
    /// `location-off`, `while-using` or `precise-off` while the watch is armed or tracking but cannot record.
    var blocked: String?
    /// Points the phone has not acknowledged yet.
    var waiting = 0

    /// Shown before the app has mirrored anything, and before the first unlock after a restart, when the
    /// shared defaults cannot be read. It says tracking is not active; it is never taken as the real state.
    static let placeholder = ComplicationState(state: "idle")

    static func load(currentBoot: TimeInterval = ComplicationRestart.currentBootTime()) -> ComplicationState {
        guard let defaults = UserDefaults(suiteName: suite), let state = defaults.string(forKey: "complication.state") else {
            return .placeholder
        }
        let storedBoot = defaults.object(forKey: "complication.bootTime") as? Double
        switch ComplicationRestart.outcome(state: state, storedBoot: storedBoot, currentBoot: currentBoot) {
        case .reArm: return ComplicationState(state: "needs-re-arm")
        case .unchanged: break
        }
        return ComplicationState(
            state: state, blocked: defaults.string(forKey: "complication.blocked"),
            waiting: defaults.integer(forKey: "complication.waiting"))
    }

    var text: String {
        switch blocked {
        case "location-off": return "Location off"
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
        default: "Not armed"
        }
    }

    /// The corner label, short enough to follow the bezel: the waiting count when points wait (DESIGN.md),
    /// otherwise the state word ("Zone" rather than "In a zone"). Something to fix or re-arm comes first.
    var cornerText: String {
        guard blocked == nil, state != "needs-re-arm" else { return text }
        if waiting > 0 { return waiting.formatted() }
        return state == "zone-sleep" ? "Zone" : text
    }

    /// The rectangular family's second line: what to fix, the way back after a restart, or the points waiting.
    var hint: String? {
        switch blocked {
        case "location-off": return "Allow location in Settings"
        case "while-using": return "Choose Always"
        case "precise-off": return "Turn on Precise Location"
        default: break
        }
        if state == "needs-re-arm" { return "Tap to restore tracking" }
        return waiting > 0 ? "\(waiting.formatted()) waiting" : nil
    }

    /// The same SF Symbol as `WatchStatus.glyph` on the watch screen: its shape carries the state, so the
    /// complication still reads in Wayfinder's red night mode or a tinted face.
    var glyph: String {
        if blocked != nil { return "location.slash" }
        return switch state {
        case "full": "location.fill"
        case "zone-sleep": "moon.fill"
        case "dormant": "location"
        case "needs-re-arm": "exclamationmark.circle.fill"
        case "stopped": "location.slash"
        default: "location.slash"
        }
    }

    /// The design-system colour for the state, the same mapping as `WatchStatus.tone` and the watch
    /// screen's `colour(for:)`.
    var colour: Color {
        if blocked != nil { return WatchColorRoles.danger }
        return switch state {
        case "full", "zone-sleep": WatchColorRoles.accent
        case "dormant", "stopped": WatchColorRoles.text2
        case "needs-re-arm": WatchColorRoles.danger
        default: WatchColorRoles.warning
        }
    }
}

struct TrackexComplicationView: View {
    @Environment(\.widgetFamily) private var environmentFamily
    let state: ComplicationState
    /// Set only by the debug screenshot renderer, which draws a family outside a widget host.
    var familyOverride: WidgetFamily?

    private var family: WidgetFamily { familyOverride ?? environmentFamily }

    var body: some View {
        content
            .widgetURL(TrackexComplicationLink.press)
            .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Label {
                    Text(state.text)
                        .foregroundStyle(WatchColorRoles.text)
                } icon: {
                    glyph
                }
                .font(MagraType.cardTitle)
                if let hint = state.hint {
                    Text(hint)
                        .font(MagraType.footnote)
                        .foregroundStyle(WatchColorRoles.text2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .accessoryInline:
            Label {
                Text("Trackex · \(state.text)")
            } icon: {
                glyph
            }
        case .accessoryCorner:
            glyph
                .widgetLabel(state.cornerText)
        default:
            ZStack {
                AccessoryWidgetBackground()
                glyph
                    .font(MagraType.section)
            }
        }
    }

    /// The state glyph in the state colour, accentable so a tinted face keeps it as the accent.
    private var glyph: some View {
        Image(systemName: state.glyph)
            .foregroundStyle(state.colour)
            .widgetAccentable()
            .accessibilityLabel(state.text)
    }
}
