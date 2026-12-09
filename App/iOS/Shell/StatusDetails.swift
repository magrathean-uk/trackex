import SwiftUI
import TrackexCore
import TrackexUI

/// Settings > Upload details (`settings.uploadDetail`): the queue, the full last upload, where the map's history
/// came from and why a saved copy shows, the waiting points and deletions explained, and anything held back
/// with the hub's own reason codes and Send again. Automatic flushing carries on regardless.
struct StatusUploadDetail: View {
    let model: AppModel
    let history: HistoryFreshness?
    var watchBatchesWaiting: Int?

    var body: some View {
        let status = model.outboxStatus
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                StatusGroup(notes: [
                    model.hubUnreachable ? SyncText.hubUnreachable : nil,
                    (watchBatchesWaiting ?? 0) > 0 ? SyncText.watchWaitingNote : nil,
                    SyncText.mapNote(history: history, pairingLoss: model.router.pairingLoss),
                    SyncText.uploadNote(status).flatMap { SyncText.hasHeldBack(status) ? nil : $0 },
                    SyncText.deletionsNote(status)
                ]) {
                    StatusValueRow(title: "Queue", value: SyncText.queue(status))
                    StatusDivider()
                    StatusValueRow(title: "Last upload", value: SettingsText.lastUpload(status))
                    StatusDivider()
                    StatusValueRow(title: "History", value: SyncText.history(history))
                    StatusDivider()
                    StatusValueRow(title: "Pending deletions", value: SyncText.count(status?.pendingDeletions))
                }
                if SyncText.hasHeldBack(status) {
                    heldBack(status)
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Upload details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(MagraColor.ground, for: .navigationBar)
        .accessibilityIdentifier("settings.uploadDetail")
    }

    private func heldBack(_ status: OutboxStatus?) -> some View {
        StatusGroup(title: "Not sent", notes: [SyncText.uploadNote(status)]) {
            StatusValueRow(
                title: "Points not sent", value: SyncText.count(status?.quarantinedPoints),
                tint: (status?.quarantinedPoints ?? 0) > 0 ? MagraColor.danger : nil)
            StatusDivider()
            StatusValueRow(title: "Operations not sent", value: SyncText.operations(status?.quarantinedOperations))
            if let reason = SyncText.heldBackReason(status) {
                StatusDivider()
                StatusValueRow(title: "Hub reason", value: reason, selectable: true)
            }
            StatusDivider()
            Button { Task { await model.sendHeldBackAgain() } } label: {
                StatusActionLabel(title: "Send Again", enabled: SyncText.canSendAgain(status))
            }
                .buttonStyle(MagraPlainButtonStyle())
                .disabled(!SyncText.canSendAgain(status))
                .accessibilityLabel(SyncText.sendAgainLabel(status))
                .accessibilityIdentifier("sync.sendAgain")
        }
    }
}

/// Settings > Hub (`settings.hubDetail`): the address with Copy, the pairing and when it renews, Pair or Pair again,
/// which asks first before forgetting a valid pairing, and Unpair, which asks first and only forgets.
struct StatusHubDetail: View {
    let model: AppModel
    @State private var showPairing = false
    @State private var confirmPairAgain = false
    @State private var confirmUnpair = false
    @State private var copied = false
    @State private var pairingError: String?
    /// "Test connection": the run in progress or finished, and a counter that starts the next one.
    @State private var connectionTest: ConnectionTest?
    @State private var testRun = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                StatusGroup(notes: [SettingsText.pairingNote(model.router.pairing), pairingError]) {
                    addressRow
                    StatusDivider()
                    StatusValueRow(title: "Pairing", value: SettingsText.pairing(model.router.pairing, loss: model.router.pairingLoss))
                    StatusDivider()
                    Button {
                        // Nothing to remove when the pairing is already lost: go straight to a new invitation.
                        if model.router.pairingLoss != nil {
                            showPairing = true
                        } else {
                            confirmPairAgain = true
                        }
                    } label: {
                        StatusActionLabel(title: model.router.pairingLoss == .notPaired ? "Pair" : "Pair Again")
                    }
                    .buttonStyle(MagraPlainButtonStyle())
                    .accessibilityIdentifier("settings.pairAgain")
                    if model.router.isPaired {
                        StatusDivider()
                        testConnectionButton
                    }
                }
                if model.router.isPaired {
                    StatusGroup {
                        Button { confirmUnpair = true } label: { StatusActionLabel(title: "Unpair", destructive: true) }
                            .buttonStyle(MagraPlainButtonStyle())
                            .accessibilityIdentifier("settings.unpair")
                    }
                }
                if let connectionTest {
                    connectionResult(connectionTest)
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Hub")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(MagraColor.ground, for: .navigationBar)
        .accessibilityIdentifier("settings.hubDetail")
        .confirmationDialog("Pair again?", isPresented: $confirmPairAgain, titleVisibility: .visible) {
            Button("Pair Again", role: .destructive) { Task { await pairAgain() } }
        } message: {
            Text("This removes the pairing from this iPhone only. Your history on the hub is not touched. "
                + "You need a new invitation from the hub.")
        }
        .confirmationDialog("Unpair this iPhone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { Task { pairingError = await model.forgetPairing() } }
        } message: {
            Text("This iPhone stops sending to your hub and keeps new points until you pair again. "
                + "Your history on the hub is not touched. Pairing again needs a new invitation from the hub.")
        }
        .pairingSheet(isPresented: $showPairing, model: model)
        .task { await model.router.refresh() }
        // The same three checks as first run, started by the row and cancelled when this page goes away.
        .task(id: testRun) {
            guard testRun > 0, let connectionTest else { return }
            await connectionTest.run()
        }
    }

    private var testRunning: Bool { connectionTest?.phase == .running }

    /// The address (A6): wraps only after its dots, colons and slashes, never inside a number, and copies with
    /// one tap on the trailing control while paired.
    private var addressRow: some View {
        let address = SettingsText.hubAddress(model.router.pairing)
        return HStack(alignment: .center, spacing: MagraSpace.s) {
            StatusValueRow(title: "Address", value: SettingsText.wrappableAddress(address), selectable: true)
            if model.router.isPaired {
                Button {
                    UIPasteboard.general.string = address
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(MagraType.bodyEmphasized)
                        .frame(minWidth: MagraLayout.minimumTapTarget, minHeight: MagraLayout.minimumTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MagraPlainButtonStyle())
                .foregroundStyle(.tint)
                .padding(.trailing, MagraSpace.s)
                .accessibilityLabel(copied ? "Address copied" : "Copy address")
                .accessibilityIdentifier("settings.copyAddress")
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private var testConnectionButton: some View {
        Button {
            connectionTest = ConnectionTest(hub: model.services.hub)
            testRun += 1
        } label: {
            StatusActionLabel(title: "Test Connection", enabled: !testRunning)
        }
        .buttonStyle(MagraPlainButtonStyle())
        .disabled(testRunning)
        .accessibilityIdentifier("settings.testConnection")
    }

    /// The checks as rows (waiting, checking, passed or the failure), then what to do about a failure.
    private func connectionResult(_ test: ConnectionTest) -> some View {
        let failure = test.failure
        return StatusGroup(
            notes: [failure.map { $0.message(hubIsLocal: test.hubIsLocal) }]
        ) {
            ForEach(ConnectionCheck.allCases, id: \.rawValue) { check in
                if check.rawValue > 0 { StatusDivider() }
                let state = test.states[check.rawValue]
                StatusValueRow(
                    title: state == .passed ? check.passedTitle : check.title, value: state.summary,
                    tone: Self.tone(state))
            }
        }
        .accessibilityIdentifier("settings.connectionTest")
    }

    private static func tone(_ state: ConnectionCheckState) -> MagraStatus.Tone? {
        switch state {
        case .failed: .danger
        case .passed: .success
        default: nil
        }
    }

    private func pairAgain() async {
        pairingError = await model.forgetPairing()
        if pairingError == nil { showPairing = true }
    }
}

/// Rows in one card, under an optional section header, with footnotes below.
struct StatusGroup<Content: View>: View {
    var title: String?
    var notes: [String?] = []
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            if let title {
                MagraSection(title) { card }
            } else {
                card
            }
            ForEach(notes.compactMap { $0 }, id: \.self) { note in
                Text(note)
                    .font(MagraType.footnote)
                    .foregroundStyle(MagraColor.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var card: some View {
        MagraCard(padding: 0) {
            VStack(spacing: 0) { content }
        }
    }
}

/// The label of a text action row in a card: accent ink on a 44 pt row; text-2 while disabled.
struct StatusActionLabel: View {
    let title: String
    var enabled = true
    /// A destructive answer to a danger state takes the danger ink.
    var destructive = false

    var body: some View {
        Text(title)
            .font(MagraType.bodyEmphasized)
            .foregroundStyle(ink)
            // Wraps at the largest text sizes instead of being cut (B7: Hub and Diagnostics clipped).
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, MagraSpace.s)
            .frame(maxWidth: .infinity, minHeight: MagraLayout.rowMinHeight, alignment: .leading)
            .padding(.horizontal, MagraSpace.cardPadding)
            .contentShape(Rectangle())
    }

    private var ink: AnyShapeStyle {
        guard enabled else { return AnyShapeStyle(MagraColor.text2) }
        return destructive ? AnyShapeStyle(MagraColor.danger) : AnyShapeStyle(.tint)
    }
}

/// A read-only title and value, side by side where they fit, the value under the title where they do not. A
/// tone turns the value into a status word.
struct StatusValueRow: View {
    let title: String
    let value: String
    var tint: Color?
    var tone: MagraStatus.Tone?
    var selectable = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) {
                        titleText
                        Spacer(minLength: MagraSpace.s)
                        valueText.multilineTextAlignment(.trailing)
                    }
                    stacked
                }
            }
        }
        .padding(.horizontal, MagraSpace.cardPadding)
        .padding(.vertical, MagraSpace.s)
        .frame(minHeight: MagraLayout.rowMinHeight)
        .accessibilityElement(children: .combine)
    }

    /// The value under the title, both wrapping: always at the accessibility sizes, so nothing is clipped.
    private var stacked: some View {
        VStack(alignment: .leading, spacing: MagraSpace.stack) {
            titleText
            valueText
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: some View {
        Text(title).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var valueText: some View {
        if let tone {
            MagraStatus(value, tone: tone).fixedSize(horizontal: false, vertical: true)
        } else {
            let text = Text(value)
                .font(MagraType.body.monospacedDigit())
                .foregroundStyle(tint ?? MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
            if selectable { text.textSelection(.enabled) } else { text }
        }
    }
}
