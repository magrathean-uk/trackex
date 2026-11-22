import SwiftUI
import TrackexCore
import TrackexUI

/// The Sync sheet (docs/design/mockups/sync.html), opened from the map's status dot and its menu. It
/// answers one question, whether everything is on the hub, from `AppModel.outboxStatus`, the map's
/// history freshness, the Location setting and the notification answer. Its one action is Open Settings
/// while tracking is stopped; the outbox flushes by itself.
struct SyncSheet: View {
    let model: AppModel
    let history: HistoryFreshness?
    /// Read when the sheet is made, so the first frame already shows whether tracking runs.
    @State private var location: LocationSetting? = PermissionRequester.currentLocationSetting()
    @State private var showPairing = false
    @Environment(\.scenePhase) private var scenePhase

    private var stopped: MapStopCause? { location.flatMap(MapStopCause.init) }
    /// The map's status dot is red whenever Location is not Always and precise, including before it was asked.
    private var trackingStopped: Bool { location.map { !$0.allowsTracking } ?? false }
    private var pairingLoss: PairingLoss? { model.router.pairingLoss }

    var body: some View {
        let status = model.outboxStatus
        // The header sits above the list, so the list's own top spacing does not leave a gap under it.
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: TTSpace.m) {
                SyncHeader(
                    headline: SyncHeadline(
                        status, history: history, stopped: stopped, trackingStopped: trackingStopped,
                        pairingLoss: pairingLoss, notificationsAllowed: model.notificationAnswer != .refused),
                    caption: SyncText.caption(
                        status, stopMessage: stopped?.message ?? (trackingStopped ? SyncText.notSetUp : nil),
                        pairingLoss: pairingLoss))
                if trackingStopped {
                    Button("Open Settings") { PermissionRequester.openSystemSettings() }
                        .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                        .accessibilityIdentifier("sync.openSettings")
                }
                if pairingLoss != nil {
                    Button("Pair") { showPairing = true }
                        .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                        .accessibilityIdentifier("sync.pair")
                }
            }
            .padding(.horizontal, TTSpace.xl + TTSpace.xs)
            .padding(.top, TTSpace.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
            List {
                if model.notificationAnswer == .refused {
                    Section { NotificationsBanner() }
                        .listRowBackground(Color.surfaceRaised)
                }

                Section {
                    row("Waiting points", SyncText.count(status?.pendingPoints), highlight: pendingColour(status?.pendingPoints))
                    row("Queue", SyncText.queue(status))
                    row("Last upload", SettingsText.lastUpload(status))
                    row("Held back points", SyncText.count(status?.quarantinedPoints),
                        highlight: (status?.quarantinedPoints ?? 0) > 0 ? .statusError : nil)
                    if let reason = SyncText.heldBackReason(status) {
                        row("Hub reason", reason)
                    }
                    if SyncText.hasHeldBack(status) {
                        Button("Send again") { Task { await model.sendHeldBackAgain() } }
                            .font(TTType.rowTitle)
                            .accessibilityLabel(SyncText.sendAgainLabel(status))
                            .accessibilityIdentifier("sync.sendAgain")
                            .listRowBackground(Color.surfaceRaised)
                    }
                } header: {
                    TTListSectionHeader("Upload")
                } footer: {
                    if let note = SyncText.uploadNote(status) { Text(note).font(TTType.footnote) }
                }

                Section {
                    row("Pending deletions", SyncText.count(status?.pendingDeletions),
                        highlight: pendingColour(status?.pendingDeletions))
                } header: {
                    TTListSectionHeader("Deletions")
                } footer: {
                    if let note = SyncText.deletionsNote(status) { Text(note).font(TTType.footnote) }
                }

                Section {
                    row("History", SyncText.history(history))
                } header: {
                    TTListSectionHeader("Map")
                } footer: {
                    if let note = SyncText.mapNote(history: history, pairingLoss: pairingLoss) {
                        Text(note).font(TTType.footnote)
                    }
                }

                Section {
                    row("Address", SettingsText.hubAddress(model.router.pairing))
                } header: {
                    TTListSectionHeader("Hub")
                }
            }
            .listSectionSpacing(.compact)
            .scrollContentBackground(.hidden)
            .ttListRowHeight()
        }
        .background(Color.surfaceBase)
        .pairingSheet(isPresented: $showPairing, model: model)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            location = PermissionRequester.currentLocationSetting()
            await model.refreshNotificationAnswer()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { location = PermissionRequester.currentLocationSetting() }
        }
    }

    private func row(_ title: String, _ value: String, highlight: Color? = nil) -> some View {
        LabeledContent {
            Text(value)
                .font(TTType.rowTitle.monospacedDigit())
                .foregroundStyle(highlight ?? Color.textSecondary)
        } label: {
            Text(title).font(TTType.rowTitle)
        }
        .ttListRow()
    }

    private func pendingColour(_ count: Int?) -> Color? {
        (count ?? 0) > 0 ? .statusPending : nil
    }
}

/// The sheet's header: one glyph and one line for the most pressing state, then the last upload.
private struct SyncHeader: View {
    let headline: SyncHeadline
    let caption: String

    var body: some View {
        HStack(spacing: TTSpace.m) {
            Image(systemName: headline.symbol)
                .font(TTType.metricValue)
                .foregroundStyle(headline.colour)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline.title)
                    .font(TTType.bannerTitle)
                    .foregroundStyle(Color.textPrimary)
                Text(caption)
                    .font(TTType.caption)
                    .foregroundStyle(Color.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, TTSpace.xs)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sync.headline")
    }
}

/// The header line, most pressing first: tracking stopped, held-back points, a lost pairing, an
/// unreachable hub, waiting points, a waiting deletion or operation, notifications off, then "Everything
/// is on the hub". It follows the map's status dot: it is green only while the dot is hidden.
struct SyncHeadline: Equatable {
    enum Tone: Equatable { case ok, pending, error, neutral }

    let symbol: String
    let title: String
    let tone: Tone

    init(
        _ status: OutboxStatus?, history: HistoryFreshness?, stopped: MapStopCause? = nil, trackingStopped: Bool = false,
        pairingLoss: PairingLoss? = nil, notificationsAllowed: Bool = true
    ) {
        if stopped != nil || trackingStopped {
            (symbol, title, tone) = ("location.slash.fill", "Tracking stopped", .error)
            return
        }
        guard let status else {
            (symbol, title, tone) = ("arrow.triangle.2.circlepath", "Checking the outbox", .neutral)
            return
        }
        if status.quarantinedPoints > 0 || status.quarantinedOperations > 0 {
            let title = status.quarantinedPoints > 0
                ? "\(SyncText.points(status.quarantinedPoints)) held back" : "An upload was held back"
            (symbol, self.title, tone) = ("exclamationmark.triangle.fill", title, .error)
        } else if let pairingLoss {
            // The saved copy is on screen because there is no pairing, not because the hub is down.
            (symbol, title, tone) = ("link.badge.plus", pairingLoss.headline, .pending)
        } else if history?.isSavedCopy == true {
            let cause = history?.cause ?? .unreachable
            (symbol, title, tone) = (cause.symbolName, cause.statusPhrase.prefix(1).uppercased() + cause.statusPhrase.dropFirst(), .pending)
        } else if status.pendingPoints > 0 {
            (symbol, title, tone) = ("arrow.up.circle", "\(SyncText.points(status.pendingPoints)) waiting", .pending)
        } else if status.pendingDeletions > 0 {
            let noun = status.pendingDeletions == 1 ? "deletion" : "deletions"
            (symbol, title, tone) = ("arrow.up.circle", "\(status.pendingDeletions) \(noun) waiting", .pending)
        } else if status.queuedOperations > 0 {
            (symbol, title, tone) = ("arrow.up.circle", "Upload waiting", .pending)
        } else if !notificationsAllowed {
            (symbol, title, tone) = ("bell.slash", "Notifications are off", .pending)
        } else if history == nil {
            // Nothing to send, but the map has not heard from the hub, so do not claim it is all there.
            (symbol, title, tone) = ("arrow.triangle.2.circlepath", "Nothing waiting to upload", .neutral)
        } else {
            (symbol, title, tone) = ("checkmark.circle.fill", "Everything is on the hub", .ok)
        }
    }

    var colour: Color {
        switch tone {
        case .ok: .statusOK
        case .pending: .statusPending
        case .error: .statusError
        case .neutral: .textSecondary
        }
    }
}

/// The sheet's values and notes, worded as in the mockup.
enum SyncText {
    static func points(_ count: Int) -> String {
        count == 1 ? "1 point" : "\(count.formatted()) points"
    }

    static func count(_ value: Int?) -> String {
        value.map { $0.formatted() } ?? "-"
    }

    static func queue(_ status: OutboxStatus?) -> String {
        SettingsText.queue(status)
    }

    /// Shown under the headline when tracking cannot start because Location was never answered.
    static let notSetUp = "Location is not set up"

    /// The line under the headline: why tracking stopped, else what a lost pairing needs, else the last upload.
    static func caption(_ status: OutboxStatus?, stopMessage: String?, pairingLoss: PairingLoss?) -> String {
        stopMessage ?? pairingLoss?.cardText ?? lastUpload(status)
    }

    static func lastUpload(_ status: OutboxStatus?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let status else { return "Last upload unknown" }
        guard let date = status.lastUploadAt else { return "No upload yet" }
        return "Last upload \(moment(date, now: now, calendar: calendar))"
    }

    static func history(_ history: HistoryFreshness?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let history else { return "Not loaded" }
        if history.isSavedCopy { return "Saved copy" }
        return "Updated \(moment(history.fetchedAt, now: now, calendar: calendar))"
    }

    static func uploadNote(_ status: OutboxStatus?) -> String? {
        guard let status else { return nil }
        if status.quarantinedPoints > 0 || status.quarantinedOperations > 0 {
            return "The hub did not accept some of what this phone sent. It stays on this phone. Send again tries the points once more. "
                + "Held back deletions are not sent again."
        }
        if status.pendingPoints > 0 { return "Points stay on this phone until the hub confirms them." }
        return nil
    }

    static func hasHeldBack(_ status: OutboxStatus?) -> Bool {
        (status?.quarantinedPoints ?? 0) > 0 || (status?.quarantinedOperations ?? 0) > 0
    }

    /// The hub's own reasons for what it refused, each once; nil when none were kept.
    static func heldBackReason(_ status: OutboxStatus?) -> String? {
        guard let reasons = status?.quarantineReasons, !reasons.isEmpty else { return nil }
        return reasons.joined(separator: ", ")
    }

    /// What VoiceOver says for the Send again button.
    static func sendAgainLabel(_ status: OutboxStatus?) -> String {
        guard let status, status.quarantinedPoints > 0 else { return "Send held back uploads again" }
        return "Send \(points(status.quarantinedPoints)) held back again"
    }

    static func deletionsNote(_ status: OutboxStatus?) -> String? {
        (status?.pendingDeletions ?? 0) > 0 ? "A deletion shows as pending until the hub confirms it." : nil
    }

    static func mapNote(history: HistoryFreshness?, pairingLoss: PairingLoss? = nil) -> String? {
        guard let history, history.isSavedCopy else { return nil }
        if pairingLoss != nil || history.cause?.needsPairing == true { return "Showing saved history." }
        return history.hubIsCatchingUp ? "Showing saved history while the hub catches up." : "Showing saved history, hub unreachable."
    }

    /// "9:38" today, "yesterday 18:12", otherwise the abbreviated date and time.
    private static func moment(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday \(time)"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
