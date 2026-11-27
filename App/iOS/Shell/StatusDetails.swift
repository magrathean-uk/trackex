import SwiftUI
import TrackexCore
import TrackexStore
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
            VStack(alignment: .leading, spacing: TTSpace.m) {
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
            .padding(.horizontal, TTSpace.l)
            .padding(.vertical, TTSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("Upload details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.surfaceBase, for: .navigationBar)
        .accessibilityIdentifier("settings.uploadDetail")
    }

    private func heldBack(_ status: OutboxStatus?) -> some View {
        StatusGroup(title: "Held back", notes: [SyncText.uploadNote(status)]) {
            StatusValueRow(
                title: "Held back points", value: SyncText.count(status?.quarantinedPoints),
                tint: (status?.quarantinedPoints ?? 0) > 0 ? .statusError : nil)
            StatusDivider()
            StatusValueRow(title: "Held back operations", value: SyncText.operations(status?.quarantinedOperations))
            if let reason = SyncText.heldBackReason(status) {
                StatusDivider()
                StatusValueRow(title: "Hub reason", value: reason, selectable: true)
            }
            StatusDivider()
            Button("Send again") { Task { await model.sendHeldBackAgain() } }
                .font(TTType.rowTitle)
                .foregroundStyle(SyncText.canSendAgain(status) ? Color.trackexAccent : Color.textTertiary)
                .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget, alignment: .leading)
                .padding(.horizontal, TTSpace.m)
                .contentShape(Rectangle())
                .disabled(!SyncText.canSendAgain(status))
                .accessibilityLabel(SyncText.sendAgainLabel(status))
                .accessibilityIdentifier("sync.sendAgain")
        }
    }
}

/// Settings > Hub (`settings.hubDetail`): the address, the pairing and its expiry, and Pair or Pair again, which
/// asks first before forgetting a valid pairing.
struct StatusHubDetail: View {
    let model: AppModel
    @State private var showPairing = false
    @State private var confirmPairAgain = false
    @State private var pairingError: String?
    /// "Test connection": the run in progress or finished, and a counter that starts the next one.
    @State private var connectionTest: ConnectionTest?
    @State private var testRun = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TTSpace.m) {
                StatusGroup(notes: [pairingError]) {
                    StatusValueRow(title: "Address", value: SettingsText.hubAddress(model.router.pairing), selectable: true)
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
                        Text(model.router.pairingLoss == .notPaired ? "Pair" : "Pair again")
                            .font(TTType.rowTitle)
                            .foregroundStyle(Color.trackexAccent)
                            .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget, alignment: .leading)
                            .padding(.horizontal, TTSpace.m)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.pairAgain")
                    if model.router.isPaired {
                        StatusDivider()
                        testConnectionButton
                    }
                }
                if let work = model.previousHubWork {
                    previousHub(work)
                }
                if let connectionTest {
                    connectionResult(connectionTest)
                }
            }
            .padding(.horizontal, TTSpace.l)
            .padding(.vertical, TTSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("Hub")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.surfaceBase, for: .navigationBar)
        .accessibilityIdentifier("settings.hubDetail")
        .confirmationDialog("Pair again?", isPresented: $confirmPairAgain, titleVisibility: .visible) {
            Button("Pair again", role: .destructive) { Task { await pairAgain() } }
        } message: {
            Text("This removes the pairing from this iPhone only. Your history on the hub is not touched. "
                + "You need a new invitation from the hub.")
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

    /// Points recorded for the hub paired before wait here until the owner sends them on or discards them (#220).
    private func previousHub(_ work: PreviousHubWork) -> some View {
        StatusGroup(title: "Waiting for the previous hub", notes: [SyncText.previousHubNote(work)]) {
            choiceButton("Send to this hub", identifier: "settings.previousHub.send") {
                await model.resolvePreviousHub(send: true)
            }
            StatusDivider()
            choiceButton("Discard", tint: .statusError, identifier: "settings.previousHub.discard") {
                await model.resolvePreviousHub(send: false)
            }
        }
        .accessibilityIdentifier("settings.previousHub")
    }

    private func choiceButton(
        _ title: String, tint: Color = .trackexAccent, identifier: String, action: @escaping () async -> Void
    ) -> some View {
        Button { Task { await action() } } label: {
            Text(title)
                .font(TTType.rowTitle)
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget, alignment: .leading)
                .padding(.horizontal, TTSpace.m)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private var testConnectionButton: some View {
        Button {
            connectionTest = ConnectionTest(hub: model.services.hub)
            testRun += 1
        } label: {
            Text("Test connection")
                .font(TTType.rowTitle)
                .foregroundStyle(testRunning ? Color.textTertiary : Color.trackexAccent)
                .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget, alignment: .leading)
                .padding(.horizontal, TTSpace.m)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                    tint: Self.tint(state))
            }
        }
        .accessibilityIdentifier("settings.connectionTest")
    }

    private static func tint(_ state: ConnectionCheckState) -> Color? {
        switch state {
        case .failed: .statusError
        case .passed: .statusOK
        default: nil
        }
    }

    private func pairAgain() async {
        pairingError = await model.forgetPairing()
        if pairingError == nil { showPairing = true }
    }
}

/// Rows on one raised surface, with an optional caption above and footnotes below.
struct StatusGroup<Content: View>: View {
    var title: String?
    var notes: [String?] = []
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            if let title { TTListSectionHeader(title) }
            VStack(spacing: 0) { content }
                .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
            ForEach(notes.compactMap { $0 }, id: \.self) { note in
                Text(note)
                    .font(TTType.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A read-only title and value, side by side where they fit, the value under the title where they do not.
struct StatusValueRow: View {
    let title: String
    let value: String
    var tint: Color?
    var selectable = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: TTSpace.s) {
                titleText
                Spacer(minLength: TTSpace.s)
                valueText.multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                titleText
                valueText
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, TTSpace.s)
        .frame(minHeight: TTLayout.minimumTapTarget)
        .accessibilityElement(children: .combine)
    }

    private var titleText: some View {
        Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var valueText: some View {
        let text = Text(value)
            .font(TTType.rowTitle.monospacedDigit())
            .foregroundStyle(tint ?? Color.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        if selectable { text.textSelection(.enabled) } else { text }
    }
}
