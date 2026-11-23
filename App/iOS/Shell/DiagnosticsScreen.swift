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
    @State private var export: ExportItems?
    @State private var exportError: String?
    @State private var exportWarning: String?
    @State private var confirmStop = false
    @State private var exporting = false
    @State private var confirmReplaceBackup = false
    @State private var zoneBackupText = ZoneRestore.diagnosticsText

    var body: some View {
        Form {
            Section("Build") {
                LabeledContent("Build", value: model.identity.buildNumber)
                LabeledContent("Commit", value: model.identity.commit)
            }
            Section("Zones") {
                // Read when the screen opens and after each action here; never a coordinate.
                Text(zoneBackupText)
                if ZoneRestore.backupUnreadable {
                    if confirmReplaceBackup {
                        Button("Replace with this phone's zones", role: .destructive) {
                            ZoneRestore.backup?.replaceBackup()
                            confirmReplaceBackup = false
                            zoneBackupText = ZoneRestore.diagnosticsText
                        }
                        Button("Cancel") { confirmReplaceBackup = false }
                    } else {
                        Button("Replace zone backup") { confirmReplaceBackup = true }
                    }
                }
                if !model.zonesSettled {
                    Button(ZoneRestoreText.startWithoutZones) {
                        model.chooseWithoutZones(startWithoutZones: true)
                        zoneBackupText = ZoneRestore.diagnosticsText
                    }
                    Button(ZoneRestoreText.noZonesToRestore) {
                        model.chooseWithoutZones(startWithoutZones: false)
                        zoneBackupText = ZoneRestore.diagnosticsText
                    }
                }
                Button("Check zone backup now") {
                    ZoneRestore.backup?.sync()
                    zoneBackupText = ZoneRestore.diagnosticsText
                }
            }
            Section("Watch") {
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
}
