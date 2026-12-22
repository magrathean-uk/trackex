import SwiftUI
import TrackexUI
import WidgetKit

struct TrackexEntry: TimelineEntry {
    let date: Date
    let state: ComplicationState
}

struct TrackexProvider: TimelineProvider {
    func placeholder(in context: Context) -> TrackexEntry { TrackexEntry(date: .now, state: ComplicationState(state: "dormant")) }

    /// The gallery shows the sample: before the app has run there is no state to load.
    func getSnapshot(in context: Context, completion: @escaping (TrackexEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : TrackexEntry(date: .now, state: ComplicationState.load()))
    }

    /// One entry; the app reloads the timeline whenever the state changes, and the complication looks again
    /// about every 15 minutes so that a watch restart shows even though the app has not run since.
    func getTimeline(in context: Context, completion: @escaping (Timeline<TrackexEntry>) -> Void) {
        let now = Date()
        completion(Timeline(
            entries: [TrackexEntry(date: now, state: ComplicationState.load())],
            policy: .after(now.addingTimeInterval(ComplicationRestart.refreshSeconds))))
    }
}

struct TrackexWatchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TrackexWatchWidget", provider: TrackexProvider()) { entry in
            TrackexComplicationView(state: entry.state)
        }
        .configurationDisplayName("Trackex")
        .description("Shows the tracking state.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct TrackexWatchWidgetBundle: WidgetBundle {
    var body: some Widget { TrackexWatchWidget() }
}
