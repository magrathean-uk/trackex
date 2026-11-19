import SwiftUI
import TrackexCore
import TrackexUI

/// Settings: the refused-notifications banner, hub address and pairing (with "Pair again"), the outbox
/// counts, the watch feature and the build line, whose five taps open the hidden Diagnostics screen.
struct SettingsScreen: View {
    let model: AppModel
    @State private var taps = 0
    @State private var showDiagnostics = false
    @State private var showPairing = false
    @State private var confirmPairAgain = false
    @State private var pairingError: String?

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
                row("Pairing", SettingsText.pairing(model.router.pairing, loss: model.router.pairingLoss))
                Button {
                    // Nothing to remove when the pairing is already lost: go straight to a new invitation.
                    if model.router.pairingLoss != nil {
                        showPairing = true
                    } else {
                        confirmPairAgain = true
                    }
                } label: {
                    Text(model.router.pairingLoss == .notPaired ? "Pair" : "Pair again")
                        .font(TTType.rowTitle)
                        .foregroundStyle(Color.trackexAccent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .listRowBackground(Color.surfaceRaised)
                .accessibilityIdentifier("settings.pairAgain")
            } header: {
                TTListSectionHeader("Hub")
            } footer: {
                if let pairingError { Text(pairingError).font(TTType.footnote).foregroundStyle(Color.statusError) }
            }
            Section {
                row("Last upload", SettingsText.lastUpload(model.outboxStatus))
                row("Queue", SettingsText.queue(model.outboxStatus))
                row("Held back points", model.outboxStatus.map { "\($0.quarantinedPoints)" } ?? "-")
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
        .confirmationDialog("Pair again?", isPresented: $confirmPairAgain, titleVisibility: .visible) {
            Button("Pair again", role: .destructive) { Task { await pairAgain() } }
        } message: {
            Text("This removes the pairing from this iPhone only. Your history on the hub is not touched. "
                + "You need a new invitation from the hub.")
        }
        .pairingSheet(isPresented: $showPairing, model: model)
        .task {
            await model.refreshNotificationAnswer()
            await model.router.refresh()
        }
    }

    private func pairAgain() async {
        pairingError = await model.forgetPairing()
        if pairingError == nil { showPairing = true }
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
                        .ttMinimumTapTarget()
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

    /// The pairing row; a lost pairing says why instead of just "Not paired".
    static func pairing(_ pairing: PairingState?, loss: PairingLoss?) -> String {
        switch loss {
        case .expiredOrRevoked?: return "Expired or removed on the hub"
        case .certificateChanged?: return "The hub's certificate changed"
        case .notPaired?, nil: return Self.pairing(pairing)
        }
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
        let items = status.queuedOperations == 1 ? "1 item" : "\(status.queuedOperations) items"
        return "\(items), \(status.pendingPoints) points"
    }
}
