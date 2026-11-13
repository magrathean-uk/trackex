import SwiftUI
import TrackexCore
import TrackexUI

/// Settings: the refused-notifications banner, hub address and pairing, the outbox counts, the watch
/// feature and the build line, whose five taps open the hidden Diagnostics screen.
struct SettingsScreen: View {
    let model: AppModel
    @State private var taps = 0
    @State private var showDiagnostics = false

    var body: some View {
        Form {
            if model.notificationAnswer == .refused {
                Section {
                    NotificationsBanner()
                }
            }
            Section("Hub") {
                LabeledContent("Address", value: SettingsText.hubAddress(model.router.pairing))
                LabeledContent("Pairing", value: SettingsText.pairing(model.router.pairing))
                if !model.router.isPaired {
                    NavigationLink("Pair") {
                        PairingView(model: model) {}
                    }
                }
            }
            Section("Upload") {
                LabeledContent("Last upload", value: SettingsText.lastUpload(model.outboxStatus))
                LabeledContent("Queue", value: SettingsText.queue(model.outboxStatus))
                LabeledContent("Quarantined points", value: model.outboxStatus.map { "\($0.quarantinedPoints)" } ?? "-")
                LabeledContent("Pending deletions", value: model.outboxStatus.map { "\($0.pendingDeletions)" } ?? "-")
            }
            Section("Watch") {
                NavigationLink("Watch") { FeatureHost.entry(WatchFeature.self, model.environment) }
            }
            Section {
                Text("build \(model.identity.buildNumber)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .onTapGesture {
                        taps += 1
                        if taps >= 5 {
                            taps = 0
                            showDiagnostics = true
                        }
                    }
            }
        }
        .navigationTitle("Settings")
        .navigationDestination(isPresented: $showDiagnostics) { DiagnosticsScreen(model: model) }
        .task {
            await model.refreshNotificationAnswer()
            await model.router.refresh()
        }
    }
}

/// Shown for as long as notifications are refused: the tracking-stopped alert depends on them.
struct NotificationsBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notifications are off", systemImage: "bell.slash.fill")
                .font(.headline)
                .foregroundStyle(Color.statusPending)
            Text("trackex cannot tell you when tracking has stopped. Turn notifications on in Settings.")
                .font(.subheadline)
            Button("Open Settings") { PermissionRequester.openSystemSettings() }
        }
    }
}

/// The Settings values as text.
enum SettingsText {
    static func hubAddress(_ pairing: PairingState?) -> String {
        guard case let .paired(credential)? = pairing else { return "Not set" }
        return credential.hubURL.absoluteString
    }

    static func pairing(_ pairing: PairingState?) -> String {
        switch pairing {
        case nil: return "Checking"
        case .unpaired?: return "Not paired"
        case let .paired(credential)?:
            let until = credential.expiresAt.formatted(date: .abbreviated, time: .omitted)
            return credential.atMaxLifetime ? "Paired, re-pair before \(until)" : "Paired until \(until)"
        }
    }

    static func lastUpload(_ status: OutboxStatus?) -> String {
        guard let status else { return "-" }
        return status.lastUploadAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never"
    }

    static func queue(_ status: OutboxStatus?) -> String {
        guard let status else { return "-" }
        return "\(status.queuedOperations) operations, \(status.pendingPoints) points"
    }
}
