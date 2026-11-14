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
                .listRowBackground(Color.surfaceRaised)
            }
            Section {
                row("Address", SettingsText.hubAddress(model.router.pairing))
                row("Pairing", SettingsText.pairing(model.router.pairing))
                if !model.router.isPaired {
                    NavigationLink {
                        PairingView(model: model) {}
                    } label: {
                        Text("Pair").font(TTType.rowTitle).foregroundStyle(Color.trackexAccent)
                    }
                    .listRowBackground(Color.surfaceRaised)
                }
            } header: {
                TTListSectionHeader("Hub")
            }
            Section {
                row("Last upload", SettingsText.lastUpload(model.outboxStatus))
                row("Queue", SettingsText.queue(model.outboxStatus))
                row("Quarantined points", model.outboxStatus.map { "\($0.quarantinedPoints)" } ?? "-")
                row("Pending deletions", model.outboxStatus.map { "\($0.pendingDeletions)" } ?? "-")
            } header: {
                TTListSectionHeader("Upload")
            }
            Section {
                NavigationLink {
                    FeatureHost.entry(WatchFeature.self, model.environment)
                } label: {
                    Text("Watch").font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                }
                .listRowBackground(Color.surfaceRaised)
            } header: {
                TTListSectionHeader("Watch")
            }
            Section {
                Text("build \(model.identity.buildNumber)")
                    .font(TTType.footnote)
                    .foregroundStyle(Color.textTertiary)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        taps += 1
                        if taps >= 5 {
                            taps = 0
                            showDiagnostics = true
                        }
                    }
            }
            .listRowBackground(Color.clear)
        }
        .scrollContentBackground(.hidden)
        .background(Color.surfaceBase)
        .navigationTitle("Settings")
        .toolbarBackground(Color.surfaceBase, for: .navigationBar)
        .navigationDestination(isPresented: $showDiagnostics) { DiagnosticsScreen(model: model) }
        .task {
            await model.refreshNotificationAnswer()
            await model.router.refresh()
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(value)
                .font(TTType.rowTitle.monospacedDigit())
                .foregroundStyle(Color.textSecondary)
        } label: {
            Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
        }
        .listRowBackground(Color.surfaceRaised)
    }
}

/// Shown for as long as notifications are refused: the tracking-stopped alert depends on them.
struct NotificationsBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: TTSpace.m) {
            Image(systemName: "bell.slash.fill")
                .imageScale(.large)
                .foregroundStyle(Color.statusPending)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: TTSpace.s) {
                Text("Notifications are off")
                    .font(TTType.bannerTitle)
                    .foregroundStyle(Color.statusPending)
                Text("trackex cannot tell you when tracking has stopped. Turn notifications on in Settings.")
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    PermissionRequester.openSystemSettings()
                } label: {
                    Text("Open Settings")
                        .font(TTType.bannerTitle)
                        .foregroundStyle(Color.textPrimary)
                        .padding(.horizontal, TTSpace.l)
                        .padding(.vertical, TTSpace.s)
                        .background(Color.surfaceControl, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, TTSpace.xs)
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
