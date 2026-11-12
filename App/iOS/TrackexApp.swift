import SwiftUI

@main
struct TrackexApp: App {
    var body: some Scene {
        WindowGroup {
            VStack {
                WatchFeature.entry
                ZonesFeature.entry
                MapFeature.entry
                DayFeature.entry
                ImportFeature.entry
            }
        }
    }
}
