import SwiftUI
import WidgetKit

/// The pilot complication. A tap opens the watch app with `trackex://press?trigger=complication`, which
/// starts full tracking under mechanism B in that one press (arms under A); the location session starts in
/// the app because it must begin in the foreground.
enum TrackexComplicationLink {
    static let press = URL(string: "trackex://press?trigger=complication")
}

struct TrackexEntry: TimelineEntry { let date: Date }

struct TrackexProvider: TimelineProvider {
    func placeholder(in context: Context) -> TrackexEntry { TrackexEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (TrackexEntry) -> Void) { completion(TrackexEntry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<TrackexEntry>) -> Void) {
        completion(Timeline(entries: [TrackexEntry(date: .now)], policy: .never))
    }
}

struct TrackexComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .widgetURL(TrackexComplicationLink.press)
            .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryRectangular:
            Label("Track", systemImage: "location.fill")
        case .accessoryInline:
            Text("Trackex: track")
        case .accessoryCorner:
            Image(systemName: "location.fill")
                .widgetLabel("Track")
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "location.fill")
            }
        }
    }
}

struct TrackexWatchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TrackexWatchWidget", provider: TrackexProvider()) { _ in TrackexComplicationView() }
            .configurationDisplayName("Trackex")
            .description("Starts tracking in one tap.")
            .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct TrackexWatchWidgetBundle: WidgetBundle {
    var body: some Widget { TrackexWatchWidget() }
}
