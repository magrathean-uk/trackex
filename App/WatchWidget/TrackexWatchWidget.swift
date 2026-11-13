import SwiftUI
import TrackexUI
import WidgetKit

/// The complication leads with the state glyph (the watch screen's glyph and colour) and opens the app through
/// `trackex://press`. The app takes that as one press, so under B a single tap starts tracking and under A
/// it arms or re-arms. A location session has to begin in the foreground, so the tap opens the app.
enum TrackexComplicationLink {
    static let press = URL(string: "trackex://press")
}

/// What the app mirrors into the shared defaults suite (`ComplicationMirror` in the app writes the keys).
struct ComplicationState: Equatable {
    static let suite = "group.com.magrathean.trackex.watch"

    var state: String
    var mode: String

    static let placeholder = ComplicationState(state: "idle", mode: "a")

    static func load() -> ComplicationState {
        guard let defaults = UserDefaults(suiteName: suite), let state = defaults.string(forKey: "complication.state") else {
            return .placeholder
        }
        return ComplicationState(
            state: state,
            mode: defaults.string(forKey: "complication.mode") ?? "a")
    }

    var text: String {
        switch state {
        case "full": "Tracking"
        case "zone-sleep": "In a zone"
        case "dormant": "Armed"
        case "needs-re-arm": "Re-arm"
        case "stopped": "Stopped"
        default: mode == "a" ? "Not armed" : "Idle"
        }
    }

    /// The corner label, short enough to follow the bezel ("Zone" rather than "In a zone").
    var cornerText: String { state == "zone-sleep" ? "Zone" : text }

    /// The rectangular family's second line; only the re-arm state has something to add without data.
    var hint: String? { state == "needs-re-arm" ? "Tap to restore tracking" : nil }

    /// The same SF Symbol as `WatchStatus.glyph` on the watch screen: its shape carries the state, so the
    /// complication still reads in Wayfinder's red night mode or a tinted face.
    var glyph: String {
        switch state {
        case "full": "location.fill"
        case "zone-sleep": "moon.fill"
        case "dormant": "location"
        case "needs-re-arm": "exclamationmark.circle.fill"
        case "stopped": "location.slash"
        default: mode == "a" ? "location.slash" : "location"
        }
    }

    /// The design-system colour for the state, the same mapping as `WatchStatus.tone` and the watch
    /// screen's `colour(for:)`.
    var colour: Color {
        switch state {
        case "full", "zone-sleep": .trackexAccent
        case "dormant", "stopped": .textSecondary
        case "needs-re-arm": .statusError
        default: mode == "a" ? .statusPending : .textSecondary
        }
    }
}

struct TrackexEntry: TimelineEntry {
    let date: Date
    let state: ComplicationState
}

struct TrackexProvider: TimelineProvider {
    func placeholder(in context: Context) -> TrackexEntry { TrackexEntry(date: .now, state: .placeholder) }

    func getSnapshot(in context: Context, completion: @escaping (TrackexEntry) -> Void) {
        completion(TrackexEntry(date: .now, state: ComplicationState.load()))
    }

    /// One entry; the app reloads the timeline whenever the state changes.
    func getTimeline(in context: Context, completion: @escaping (Timeline<TrackexEntry>) -> Void) {
        completion(Timeline(entries: [TrackexEntry(date: .now, state: ComplicationState.load())], policy: .never))
    }
}

struct TrackexComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let state: ComplicationState

    var body: some View {
        content
            .widgetURL(TrackexComplicationLink.press)
            .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: TTSpace.xs) {
                Label {
                    Text(state.text)
                        .foregroundStyle(Color.textPrimary)
                } icon: {
                    glyph
                }
                .font(TTType.cardTitle)
                if let hint = state.hint {
                    Text(hint)
                        .font(TTType.footnote)
                        .foregroundStyle(Color.textSecondary)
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
                    .font(TTType.section)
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

struct TrackexWatchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TrackexWatchWidget", provider: TrackexProvider()) { entry in
            TrackexComplicationView(state: entry.state)
        }
        .configurationDisplayName("Trackex")
        .description("Shows the tracking state and opens the app.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct TrackexWatchWidgetBundle: WidgetBundle {
    var body: some Widget { TrackexWatchWidget() }
}
