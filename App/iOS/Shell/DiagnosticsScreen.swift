import SwiftUI
import TrackexCore
import TrackexUI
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

/// The pilot Diagnostics screen (the Settings row, or five taps on the Settings build line; absent from an App
/// Store install, see `DiagnosticsAccess`): build identity, the watch staleness threshold, "exit in background",
/// "stop relaunch services and exit" for the device checks, the log export and the zones file for
/// `tools/e2e/day-check.sh`.
struct DiagnosticsScreen: View {
    let model: AppModel
    @State private var export: ExportItems?
    @State private var exportError: String?
    @State private var exportWarning: String?
    @State private var confirmStop = false
    @State private var exporting = false
    @State private var zoneBackupText = ZoneRestore.diagnosticsText

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                buildSection
                zonesSection
                watchSection
                toolsSection
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Diagnostics")
        .sheet(item: $export) { items in ActivityView(items: items.urls) }
    }

    private var buildSection: some View {
        SettingsSection("Build") {
            StatusValueRow(title: "Build", value: model.identity.buildNumber)
            SettingsDivider()
            StatusValueRow(title: "Commit", value: model.identity.commit)
        }
    }

    private var zonesSection: some View {
        SettingsSection("Zones") {
            // Read when the screen opens and after each action here; never a coordinate.
            note(zoneBackupText)
            // An unreadable backup is replaced from the Zones page (item 6).
            if !model.zonesSettled {
                SettingsDivider()
                action(ZoneRestoreText.startWithoutZones) {
                    model.chooseWithoutZones(startWithoutZones: true)
                    zoneBackupText = ZoneRestore.diagnosticsText
                }
                SettingsDivider()
                action(ZoneRestoreText.noZonesToRestore) {
                    model.chooseWithoutZones(startWithoutZones: false)
                    zoneBackupText = ZoneRestore.diagnosticsText
                }
            }
            SettingsDivider()
            action("Check Zone Backup Now") {
                ZoneRestore.backup?.sync()
                zoneBackupText = ZoneRestore.diagnosticsText
            }
        }
    }

    private var watchSection: some View {
        SettingsSection("Watch") {
            Stepper(
                "Stale after \(model.settings.staleAfterSeconds) s",
                value: Binding(
                    get: { model.settings.staleAfterSeconds },
                    set: { value in model.update { $0.staleAfterSeconds = value } }),
                in: PilotSettings.staleRange, step: 30)
                .font(MagraType.bodyEmphasized)
                .foregroundStyle(MagraColor.text)
                .padding(.horizontal, MagraSpace.cardPadding)
                .frame(minHeight: MagraLayout.rowMinHeight)
        }
    }

    private var toolsSection: some View {
        SettingsSection("Tools") {
            exitRows
            SettingsDivider()
            stopRows
            SettingsDivider()
            action(exporting ? "Waiting for watch logs" : "Export Logs", enabled: !exporting) { exportLogs() }
            SettingsDivider()
            action("Export Zones") { exportZones() }
            if let exportWarning {
                SettingsDivider()
                note(exportWarning)
            }
            if let exportError {
                SettingsDivider()
                note(exportError)
            }
        }
    }

    @ViewBuilder private var exitRows: some View {
        if model.exitArmed {
            note("Armed: send the app to the background and it ends itself.")
            SettingsDivider()
            action("Disarm") { model.disarmExitInBackground() }
        } else {
            action("Exit in Background") { model.armExitInBackground() }
        }
    }

    @ViewBuilder private var stopRows: some View {
        if confirmStop {
            note("Tracking and its relaunch services stop and the app exits. Open the app to start them again.")
            SettingsDivider()
            Button(role: .destructive) { model.stopRelaunchServicesAndExit() } label: {
                StatusActionLabel(title: "Stop and Exit", destructive: true)
            }
            .buttonStyle(MagraPlainButtonStyle())
            SettingsDivider()
            action("Cancel") { confirmStop = false }
        } else {
            action("Stop Relaunch Services and Exit") { confirmStop = true }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(MagraType.body)
            .foregroundStyle(MagraColor.text2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: MagraLayout.rowMinHeight, alignment: .leading)
            .padding(.horizontal, MagraSpace.cardPadding)
            .padding(.vertical, MagraSpace.s)
    }

    private func action(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { StatusActionLabel(title: title, enabled: enabled) }
            .buttonStyle(MagraPlainButtonStyle())
            .disabled(!enabled)
    }

    private func exportLogs() {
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

    private func exportZones() {
        Task {
            do { export = ExportItems(urls: [try await model.exportZones()]); exportError = nil } catch {
                exportError = "\(error)"
            }
        }
    }
}
