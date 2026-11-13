import SwiftUI
import TrackexUI
import WidgetKit

/// The complication: it shows the state ("Re-arm" after a restart under A) and opens the app through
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

    var isTracking: Bool { state == "full" || state == "zone-sleep" }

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

    var symbol: String {
        switch state {
        case "needs-re-arm": "arrow.clockwise"
        case "full", "zone-sleep": "location.fill"
        case "dormant": "location.circle"
        default: "location"
        }
    }

    /// The design-system colour for the state, the same mapping as the app's status screen.
    var colour: Color {
        switch state {
        case "full", "zone-sleep": .statusOK
        case "needs-re-arm": .statusError
        case "dormant": .trackexAccent
        default: .textTertiary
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
            Label(state.text, systemImage: state.symbol)
                .font(.headline)
                .foregroundStyle(state.colour)
                .widgetAccentable()
        case .accessoryInline:
            Text("Trackex: \(state.text)")
                .foregroundStyle(state.colour)
        case .accessoryCorner:
            Image(systemName: state.symbol)
                .foregroundStyle(state.colour)
                .widgetAccentable()
                .widgetLabel(state.text)
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: state.symbol)
                    .foregroundStyle(state.colour)
                    .widgetAccentable()
            }
        }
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
