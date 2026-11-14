import SwiftUI
import TrackexUI
import TrackexWatchSync

/// Hidden pilot controls attached to the active tracker rather than a second tracking runtime.
struct WatchDiagnosticsView: View {
    let tracker: WatchTracker
    @State private var locating = false

    var body: some View {
        List {
            Section("Build") {
                Text("Build \(tracker.log.identity.buildNumber)")
                Text("Commit \(tracker.log.identity.commit)")
            }
            Section("Mechanism") {
                Picker("Mode", selection: Binding(get: { tracker.policy.mode }, set: { tracker.setMode($0) })) {
                    Text("A zero touch").tag(WatchMode.a)
                    Text("B one press").tag(WatchMode.b)
                }
                Text("State \(tracker.policy.state.rawValue)")
                Text("Stale after \(Int(tracker.policy.staleAfter)) s")
                Text(tracker.policy.phoneAbsent ? "Phone absent" : "Phone present")
                if let heartbeat = tracker.policy.lastHeartbeat { Text("Heartbeat \(heartbeat, style: .relative) ago") }
            }
            Section("Test zone") {
                Text("Phone zones: \(tracker.snapshot.phoneZones.count)")
                Text("Includes the phone's test zone while it is set.")
                ForEach(Array(tracker.snapshot.phoneZones.enumerated()), id: \.offset) { _, zone in
                    Text("Radius \(Int(zone.radiusMetres)) m")
                }
                Text(tracker.policy.state == .zoneSleep ? "GPS sleeping in zone" : "GPS outside zone sleep")
                if let zone = tracker.snapshot.testZone {
                    Text("Watch test zone: \(Int(zone.radiusMetres)) m")
                    Button("Clear watch test zone") { tracker.clearTestZone() }
                }
                Stepper(
                    "Watch radius \(Int(tracker.snapshot.testZoneRadius)) m",
                    value: Binding(get: { tracker.snapshot.testZoneRadius }, set: { tracker.snapshot.testZoneRadius = $0 }),
                    in: 50...1000, step: 50)
                Button(locating ? "Locating" : "Set watch test zone here") {
                    locating = true
                    Task { await tracker.setTestZoneHere(); locating = false }
                }
                .disabled(locating)
            }
            Section("Logs") {
                Button("Export logs to phone") { tracker.exportLogs() }
                if let status = tracker.logExportStatus { Text(status) }
            }
        }
        .font(TTType.pilotDetail)
        .foregroundStyle(Color.textPrimary)
        .tint(.trackexAccent)
        .navigationTitle("Diagnostics")
    }
}
