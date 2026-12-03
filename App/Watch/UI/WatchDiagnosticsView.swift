import SwiftUI
import TrackexUI
import TrackexWatchSync

/// Hidden pilot controls attached to the active tracker rather than a second tracking runtime.
struct WatchDiagnosticsView: View {
    let tracker: WatchTracker

    var body: some View {
        List {
            Section("Build") {
                Text("Build \(tracker.log.identity.buildNumber)")
                Text("Commit \(tracker.log.identity.commit)")
            }
            Section("Tracking") {
                Text("State \(tracker.policy.state.rawValue)")
                Text("Stale after \(Int(tracker.policy.staleAfter)) s")
                Text(tracker.policy.phoneAbsent ? "Phone absent" : "Phone present")
                if let heartbeat = tracker.policy.lastHeartbeat { Text("Heartbeat \(heartbeat, style: .relative) ago") }
            }
            Section("Zones") {
                Text("Phone zones: \(tracker.snapshot.phoneZones.count)")
                ForEach(Array(tracker.snapshot.phoneZones.enumerated()), id: \.offset) { _, zone in
                    Text("Radius \(Int(zone.radiusMetres)) m")
                }
                Text(tracker.policy.state == .zoneSleep ? "GPS sleeping in zone" : "GPS outside zone sleep")
            }
            Section("Logs") {
                Button("Export logs to phone") { tracker.exportLogs() }
                if let status = tracker.logExportStatus { Text(status) }
            }
        }
        .font(TrackexType.pilotDetail)
        .foregroundStyle(Color.textPrimary)
        .tint(.trackexAccent)
        .navigationTitle("Diagnostics")
    }
}
