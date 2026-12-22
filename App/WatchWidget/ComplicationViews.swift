import SwiftUI
import TrackexUI
import WidgetKit

/// The complication leads with the state glyph (the watch screen's glyph and colour) and opens the app through
/// `trackex://press?shown=<state>`. The app takes that as one press when the watch is still in the state the face
/// offered an action for, so a single tap arms or re-arms tracking; otherwise it only opens the status screen.
/// A location session has to begin in the foreground, so the tap opens the app.
extension ComplicationState {
    /// The design-system colour for the state, the same mapping as `WatchStatus.tone` and the watch
    /// screen's `colour(for:)`.
    var colour: Color {
        if activeBlock != nil { return WatchColorRoles.danger }
        return switch state {
        case "full", "zone-sleep": WatchColorRoles.accent
        case "dormant", "stopped": WatchColorRoles.text2
        case "needs-re-arm": WatchColorRoles.danger
        case "unavailable": WatchColorRoles.text2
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
            .widgetURL(state.link)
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
