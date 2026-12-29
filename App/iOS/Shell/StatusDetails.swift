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
    @State private var refusedDays: [LocalDay] = []
    /// Whether the paired hub manages its history; nil until it was read.
    @State private var managesHistory: Bool?
    @State private var sendAgainVisit = SendAgainVisit()

    var body: some View {
        let status = model.outboxStatus
        let breakdown = UploadBreakdown(watchBatchesWaiting: watchBatchesWaiting, outbox: status)
        List {
            StatusGroup(notes: [
                model.hubUnreachable ? SyncText.hubUnreachable(pairing: model.router.pairing) : nil,
                SyncText.mapNote(history: history, pairingLoss: model.router.pairingLoss),
                SyncText.uploadNote(status).flatMap { SyncText.hasHeldBack(status) ? nil : $0 },
                breakdown.watchExplanation,
                (watchBatchesWaiting ?? 0) > 0 ? SyncText.watchWaitingNote : nil
            ]) {
                ForEach(breakdown.rows, id: \.title) { row in
                    StatusValueRow(title: row.title, value: row.value)
                }
                // Only a point upload moves this; a deletion's acknowledgement has its own line below.
                StatusValueRow(title: "Last upload", value: SettingsText.lastUpload(status))
                if let acknowledged = breakdown.lastAcknowledgement {
                    StatusValueRow(
                        title: "Last Hub acknowledgement",
                        value: acknowledged.formatted(date: .abbreviated, time: .shortened))
                }
                StatusValueRow(title: "History", value: SyncText.history(history))
            }
            if SyncText.hasHeldBack(status) {
                heldBack(status)
            }
            // Apart from "Not sent", which goes when the last held item moves back to the queue.
            if let message = sendAgainVisit.message(model.sendAgain) {
                Section {
                    Text(message)
                        .accessibilityIdentifier("sync.sendAgainResult")
                    if model.sendAgain.isSending { ProgressView().accessibilityIdentifier("sync.sendAgainProgress") }
                }
            }
            RefusedDaysSection(days: refusedDays, deletions: model.environment.deletions)
            // A hub with managed history proves its own restores and takes nothing twice.
            if model.router.isPaired, managesHistory == false { SendHistoryAgainSection(outbox: model.services.outbox) }
        }
        .navigationTitle("Upload details")
        .navigationBarTitleDisplayMode(.inline)
        .task { managesHistory = await model.services.hub.managedHistoryKnown() }
        // A deletion made here, or the hub's answer to one, changes the queue.
        .task(id: status) {
            guard let tickets = try? await model.environment.deletions.refusedDays() else { return }
            refusedDays = tickets.compactMap { if case let .day(day) = $0.target { day } else { nil } }
        }
        // A result is for the visit that asked for it.
        .onDisappear { sendAgainVisit.leave(&model.sendAgain) }
        .accessibilityIdentifier("settings.uploadDetail")
    }

    private func heldBack(_ status: OutboxStatus?) -> some View {
        StatusGroup(title: "Not sent", notes: [SyncText.uploadNote(status)]) {
            StatusValueRow(
                title: "Points", value: SyncText.count(status?.quarantinedPoints),
                tint: (status?.quarantinedPoints ?? 0) > 0 ? MagraColor.danger : nil)
            StatusValueRow(title: "Operations", value: SyncText.operations(status?.quarantinedOperations))
            if let reason = SyncText.heldBackReason(status) {
                StatusValueRow(title: "Hub reason", value: reason, selectable: true)
            }
            Button("Send Again") {
                sendAgainVisit.press()
                Task { await model.sendHeldBackAgain() }
            }
            .disabled(!SyncText.canSendAgain(status) || model.sendAgain.isSending)
            .accessibilityLabel(SyncText.sendAgainLabel(status))
            .accessibilityIdentifier("sync.sendAgain")
        }
    }
}

/// One visit to Upload details, as far as Send Again's feedback goes: a result shows only on the visit that asked
/// for it; a send still running shows on any.
struct SendAgainVisit {
    private var asked = false

    mutating func press() { asked = true }

    mutating func leave(_ state: inout SendAgainState) {
        asked = false
        if !state.isSending { state = .idle }
    }

    func message(_ state: SendAgainState) -> String? {
        asked || state.isSending ? state.message : nil
    }
}

/// Settings > Hub (`settings.hubDetail`): the address with Copy, the pairing and when it renews, Pair or Pair again,
/// which keeps the current pairing until a new one replaces it, and Unpair, which asks first, then revokes and forgets.
struct StatusHubDetail: View {
    let model: AppModel
    @State private var showPairing = false
    @State private var confirmUnpair = false
    @State private var copied = false
    @State private var pairingError: String?
    /// "Test connection": the run in progress or finished, and the press that starts the next one.
    @State private var connectionRequest = ConnectionTestRequest()
    /// The pairing the shown check was started for, and when it finished. A check is shown only while that is
    /// still the current pairing (#290).
    @State private var testPairing: PairingIdentity?
    @State private var testedAt: Date?

    var body: some View {
        List {
            StatusGroup(notes: [SettingsText.pairingNote(model.router.pairing), pairingError]) {
                addressRow
                StatusValueRow(title: "Pairing", value: SettingsText.pairing(model.router.pairing, loss: model.router.pairingLoss))
                Button(model.router.pairingLoss == .notPaired ? "Pair" : "Pair Again") { showPairing = true }
                    .accessibilityIdentifier("settings.pairAgain")
                if model.router.isPaired {
                    testConnectionButton
                }
            }
            if let connectionTest = connectionRequest.test, testPairing == currentPairing {
                connectionResult(connectionTest)
            }
            if model.router.isPaired {
                Section {
                    Button("Unpair", role: .destructive) { confirmUnpair = true }
                        .accessibilityIdentifier("settings.unpair")
                }
            }
        }
        .navigationTitle("Hub")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.hubDetail")
        .confirmationDialog("Unpair this iPhone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { Task { pairingError = await model.unpair() } }
        } message: {
            Text("The hub is asked to revoke this iPhone's access. New points stay on this iPhone "
                + "until you pair again. Your history on the hub is kept. Pairing again needs a new invitation.")
        }
        .pairingSheet(isPresented: $showPairing, model: model)
        .task { await model.router.refresh() }
        // Unpairing or replacing the pairing drops the result: it was for another hub.
        .onChange(of: currentPairing) {
            connectionRequest.clear()
            testPairing = nil
            testedAt = nil
            if currentPairing != nil { pairingError = nil }
        }
        // The same three checks as first run, started by the row and cancelled when this page goes away.
        .task(id: connectionRequest.presses) {
            // Taken before the work: this task runs again when the page comes back, without a press.
            guard let connectionTest = connectionRequest.take() else { return }
            let pairing = testPairing
            await connectionTest.run()
            guard connectionRequest.test === connectionTest else { return }
            // A cancelled check has no answer, and nothing will run it again.
            guard !Task.isCancelled else {
                connectionRequest.clear()
                return
            }
            // One that ran for a pairing that has since changed records no time.
            guard pairing == currentPairing else { return }
            if connectionTest.phase == .passed || connectionTest.failure != nil { testedAt = .now }
        }
    }

    private var currentPairing: PairingIdentity? { PairingIdentity(model.router.pairing) }

    private var testRunning: Bool { connectionRequest.test?.phase == .running }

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
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.borderless)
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
        Button("Test Connection") {
            testPairing = currentPairing
            testedAt = nil
            connectionRequest.press(ConnectionTest(hub: model.services.hub))
        }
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
                let state = test.states[check.rawValue]
                StatusValueRow(
                    title: state == .passed ? check.passedTitle : check.title, value: state.summary,
                    tone: Self.tone(state))
            }
            if let testedAt {
                StatusValueRow(title: "Checked", value: testedAt.formatted(date: .omitted, time: .shortened))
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
}

/// One grouped list section under an optional header, with its notes as the section footer.
struct StatusGroup<Content: View>: View {
    var title: String?
    var notes: [String?] = []
    @ViewBuilder let content: Content

    var body: some View {
        Section {
            content
        } header: {
            if let title { Text(title) }
        } footer: {
            let shown = notes.compactMap { $0 }
            if !shown.isEmpty {
                VStack(alignment: .leading, spacing: MagraSpace.s) {
                    ForEach(shown, id: \.self) { Text($0) }
                }
            }
        }
    }
}

/// A read-only title and value as the system lists them: side by side where they fit, the value under the
/// title where they do not. A tone turns the value into a status word.
struct StatusValueRow: View {
    let title: String
    let value: String
    var tint: Color?
    var tone: MagraStatus.Tone?
    var selectable = false

    var body: some View {
        LabeledContent(title) {
            valueText
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var valueText: some View {
        if let tone {
            MagraStatus(value, tone: tone)
        } else {
            let text = Text(value)
                .monospacedDigit()
                .foregroundStyle(tint ?? MagraColor.text2)
            if selectable { text.textSelection(.enabled) } else { text }
        }
    }
}
