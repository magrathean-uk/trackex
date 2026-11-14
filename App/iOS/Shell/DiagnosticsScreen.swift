import SwiftUI
import TrackexCore
import TrackexWatchSync
import UIKit

private struct ExportItems: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct ActivityView: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The hidden Diagnostics screen (opened by five taps on the Settings build line): build identity, the
/// pilot watch settings and test zone, "exit in background", "stop relaunch services and exit" for the
/// device checks, the log export and the zones file for `tools/e2e/day-check.sh`.
struct DiagnosticsScreen: View {
    let model: AppModel
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var radius = ""
    @State private var zoneError: String?
    @State private var export: ExportItems?
    @State private var exportError: String?
    @State private var exportWarning: String?
    @State private var confirmStop = false
    @State private var exporting = false

    var body: some View {
        Form {
            Section("Build") {
                LabeledContent("Build", value: model.identity.buildNumber)
                LabeledContent("Commit", value: model.identity.commit)
            }
            Section("Watch") {
                Picker("Mechanism", selection: Binding(get: { model.settings.mode }, set: { mode in model.update { $0.mode = mode } })) {
                    Text("A zero touch").tag(WatchMode.a)
                    Text("B one press").tag(WatchMode.b)
                }
                Stepper(
                    "Stale after \(model.settings.staleAfterSeconds) s",
                    value: Binding(
                        get: { model.settings.staleAfterSeconds },
                        set: { value in model.update { $0.staleAfterSeconds = value } }),
                    in: PilotSettings.staleRange, step: 30)
                Stepper(
                    model.settings.phase.map { "Phase \($0)" } ?? "Phase not set",
                    value: Binding(get: { model.settings.phase ?? 1 }, set: { model.announcePhase($0) }), in: 1...8)
            }
            Section("Test zone") {
                TextField("Latitude", text: $latitude).keyboardType(.numbersAndPunctuation)
                TextField("Longitude", text: $longitude).keyboardType(.numbersAndPunctuation)
                TextField("Radius in metres", text: $radius).keyboardType(.decimalPad)
                Button("Use last fix") {
                    guard let fix = model.lastFix else { zoneError = "No fix yet"; return }
                    latitude = String(fix.latitude)
                    longitude = String(fix.longitude)
                    if radius.isEmpty { radius = "100" }
                    zoneError = nil
                }
                Button("Set zone") { setZone() }
                Button("Clear zone") {
                    model.update { $0.testZone = nil }
                    latitude = ""
                    longitude = ""
                    radius = ""
                    zoneError = nil
                }
                if let zoneError { Text(zoneError) }
                if let zone = model.settings.testZone {
                    Text("Set: radius \(Int(zone.radiusMetres)) m, version \(model.settings.configVersion)")
                } else {
                    Text("No test zone")
                }
            }
            Section("Tools") {
                if model.exitArmed {
                    Text("Armed: send the app to the background and it ends itself.")
                    Button("Disarm") { model.disarmExitInBackground() }
                } else {
                    Button("Exit in background") { model.armExitInBackground() }
                }
                if confirmStop {
                    Text("Tracking and its relaunch services stop and the app exits. Open the app to start them again.")
                    Button("Stop and exit", role: .destructive) { model.stopRelaunchServicesAndExit() }
                    Button("Cancel") { confirmStop = false }
                } else {
                    Button("Stop relaunch services and exit") { confirmStop = true }
                }
                Button(exporting ? "Waiting for watch logs" : "Export logs") {
                    exporting = true
                    exportError = nil
                    exportWarning = nil
                    Task {
                        defer { exporting = false }
                        do {
                            let result = try await model.exportLogs()
                            exportWarning = result.watchIncomplete ? "Watch logs are missing or partial." : nil
                            export = ExportItems(urls: result.urls)
                        } catch {
                            exportError = error.localizedDescription
                        }
                    }
                }
                .disabled(exporting)
                Button("Export zones") {
                    Task {
                        do { export = ExportItems(urls: [try await model.exportZones()]); exportError = nil } catch {
                            exportError = "\(error)"
                        }
                    }
                }
                if let exportWarning { Text(exportWarning) }
                if let exportError { Text(exportError) }
            }
        }
        .navigationTitle("Diagnostics")
        .sheet(item: $export) { items in ActivityView(items: items.urls) }
    }

    private func setZone() {
        guard let lat = Double(latitude), let lon = Double(longitude), let metres = Double(radius),
              let zone = PilotSettings.validZone(latitude: lat, longitude: lon, radius: metres) else {
            zoneError = "Needs a valid latitude, longitude and a radius of 10 to 5000 m"
            return
        }
        model.update { $0.testZone = zone }
        zoneError = nil
    }
}
