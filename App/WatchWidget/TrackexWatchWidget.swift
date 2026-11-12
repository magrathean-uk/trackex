import AppIntents
import SwiftUI
import WidgetKit

struct TrackexOpenIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Trackex"
    func perform() async throws -> some IntentResult { .result() }
}

struct TrackexEntry: TimelineEntry { let date: Date }

struct TrackexProvider: TimelineProvider {
    func placeholder(in context: Context) -> TrackexEntry { TrackexEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (TrackexEntry) -> Void) { completion(TrackexEntry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<TrackexEntry>) -> Void) {
        completion(Timeline(entries: [TrackexEntry(date: .now)], policy: .never))
    }
}

struct TrackexWatchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TrackexWatchWidget", provider: TrackexProvider()) { _ in Text("Trackex") }
    }
}

@main
struct TrackexWatchWidgetBundle: WidgetBundle {
    var body: some Widget { TrackexWatchWidget() }
}
