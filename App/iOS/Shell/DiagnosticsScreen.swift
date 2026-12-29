import SwiftUI
import TrackexCore
import TrackexDiagnostics
import TrackexUI
import TrackexWatchSync
import UIKit

private struct ActivityView: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The Diagnostics screen (the Settings row, or five taps on the Settings build line; absent from an App
/// Store install, see `DiagnosticsAccess`): build identity, the watch staleness threshold, "exit in background",
/// "stop relaunch services and exit" for the device checks, the log export and the zones file for
/// `tools/e2e/day-check.sh`.
struct DiagnosticsScreen: View {
    let model: AppModel
    /// One preparation state for the current export (#312).
    @State private var flow = DiagnosticsExportFlow()
    @State private var confirmStop = false
    @State private var zonesExport = ZonesExportRun()
    @State private var zoneBackupText = ZoneRestore.diagnosticsText

    var body: some View {
        List {
            buildSection
            zonesSection
            watchSection
            toolsSection
        }
        .navigationTitle("Diagnostics")
        .onDisappear { abandonZonesExport() }
        .sheet(isPresented: Binding(get: { flow.shareURLs != nil }, set: { if !$0 { sharingEnded() } })) {
            ActivityView(items: flow.shareURLs ?? [])
        }
        .confirmationDialog(
            "Share incomplete logs?", isPresented: Binding(get: { flow.reviewWarning != nil }, set: { if !$0 { flow.cancelReview() } }),
            titleVisibility: .visible
        ) {
            Button("Share Anyway") { flow.continueSharing() }
            Button("Try Again") { retryExport() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text((flow.reviewWarning ?? "") + " Sharing now includes the phone log and whatever the watch sent.")
        }
    }

    private var buildSection: some View {
        SettingsSection("Build") {
            StatusValueRow(title: "Build", value: model.identity.buildNumber)
            StatusValueRow(title: "Commit", value: model.identity.commit)
        }
    }

    private var zonesSection: some View {
        SettingsSection("Zones") {
            // Read when the screen opens and after each action here; never a coordinate.
            note(zoneBackupText)
            // An unreadable backup is replaced from the Zones page (item 6).
            if !model.zonesSettled {
                    action(ZoneRestoreText.startWithoutZones) {
                    model.chooseWithoutZones(startWithoutZones: true)
                    zoneBackupText = ZoneRestore.diagnosticsText
                }
                    action(ZoneRestoreText.noZonesToRestore) {
                    model.chooseWithoutZones(startWithoutZones: false)
                    zoneBackupText = ZoneRestore.diagnosticsText
                }
            }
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
                in: HeartbeatSettings.staleRange, step: 30)
        }
    }

    private var toolsSection: some View {
        SettingsSection("Tools") {
            exitRows
            stopRows
            action(flow.preparing == .logs ? "Waiting for watch logs" : "Export Logs", enabled: flow.canStart) { exportLogs() }
            if let message = flow.failure(for: .logs) { note(message) }
            action(flow.preparing == .zones ? "Preparing zones" : "Export Zones", enabled: flow.canStart) { exportZones() }
            if let message = flow.failure(for: .zones) { note(message) }
        }
    }

    @ViewBuilder private var exitRows: some View {
        if model.exitArmed {
            note("Armed: send the app to the background and it ends itself.")
            action("Disarm") { model.disarmExitInBackground() }
        } else {
            action("Exit in Background") { model.armExitInBackground() }
        }
    }

    @ViewBuilder private var stopRows: some View {
        if confirmStop {
            note("Tracking and its relaunch services stop and the app exits. Open the app to start them again.")
            Button("Stop and Exit", role: .destructive) { model.stopRelaunchServicesAndExit() }
            action("Cancel") { confirmStop = false }
        } else {
            action("Stop Relaunch Services and Exit") { confirmStop = true }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(MagraColor.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func action(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run)
            .disabled(!enabled)
    }

    /// The zones file holds every zone's centre, so it goes with the share sheet. The logs stay: a watch log's URL
    /// may be the received log itself.
    private func sharingEnded() {
        if case let .sharing(.zones, urls) = flow.phase {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        flow.sharingEnded()
    }

    private func exportLogs() {
        guard let ticket = flow.begin(.logs) else { return }
        runLogExport(ticket)
    }

    private func retryExport() {
        guard let started = flow.retry() else { return }
        runLogExport(started.ticket)
    }

    private func runLogExport(_ ticket: Int) {
        Task {
            do {
                let result = try await model.exportLogs()
                flow.finish(ticket, urls: result.urls, warning: result.watchIncomplete ? "Watch logs are missing or partial." : nil)
            } catch {
                flow.fail(ticket, message: error.localizedDescription)
            }
        }
    }

    private func exportZones() {
        guard let ticket = flow.begin(.zones) else { return }
        zonesExport.start(
            export: { try await model.exportZones() },
            finished: { result in
                switch result {
                case let .success(url): flow.finish(ticket, urls: [url], warning: nil)
                case let .failure(error):
                    flow.fail(ticket, message: "Zones could not be exported: \(error.localizedDescription)")
                }
            })
    }

    /// Leaving while the zones file is being prepared leaves no share sheet to delete it.
    private func abandonZonesExport() {
        guard flow.preparing == .zones else { return }
        zonesExport.cancel()
        flow = DiagnosticsExportFlow()
    }
}
