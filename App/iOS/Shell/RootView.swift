import SwiftUI

/// The pilot's one screen: the feature stubs and a build line; five taps on it open Diagnostics.
struct RootView: View {
    let model: AppModel
    @State private var taps = 0
    @State private var showDiagnostics = false

    var body: some View {
        VStack {
            WatchFeature.entry
            ZonesFeature.entry
            MapFeature.entry
            DayFeature.entry
            ImportFeature.entry
            Text("build \(model.identity.buildNumber)")
                .font(.footnote)
                .onTapGesture {
                    taps += 1
                    if taps >= 5 {
                        taps = 0
                        showDiagnostics = true
                    }
                }
        }
        .sheet(isPresented: $showDiagnostics) {
            NavigationStack { DiagnosticsScreen(model: model) }
        }
    }
}
