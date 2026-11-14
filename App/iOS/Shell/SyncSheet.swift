import SwiftUI
import TrackexCore
import TrackexUI

/// The Sync sheet (docs/design/mockups/sync.html), opened from the map's status dot and its menu. It
/// answers one question, whether everything is on the hub, from `AppModel.outboxStatus`, the map's
/// history freshness and the notification answer. No actions of its own: the outbox flushes by itself.
struct SyncSheet: View {
    let model: AppModel
    let history: HistoryFreshness?

    var body: some View {
        let status = model.outboxStatus
        List {
            Section {
                SyncHeader(headline: SyncHeadline(status, history: history), caption: SyncText.lastUpload(status))
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())

            if model.notificationAnswer == .refused {
                Section { NotificationsBanner() }
                    .listRowBackground(Color.surfaceRaised)
            }

            Section {
                row("Waiting points", SyncText.count(status?.pendingPoints), highlight: pendingColour(status?.pendingPoints))
                row("Queue", SyncText.queue(status))
                row("Last upload", SettingsText.lastUpload(status))
                row("Quarantined points", SyncText.count(status?.quarantinedPoints),
                    highlight: (status?.quarantinedPoints ?? 0) > 0 ? .statusError : nil)
            } header: {
                TTListSectionHeader("Upload")
            } footer: {
                if let note = SyncText.uploadNote(status) { Text(note).font(TTType.footnote) }
            }

            Section {
                row("Pending deletions", SyncText.count(status?.pendingDeletions),
                    highlight: pendingColour(status?.pendingDeletions))
                row("History", SyncText.history(history))
            } header: {
                TTListSectionHeader("Deletions and map")
            } footer: {
                if let note = SyncText.deletionsNote(status, history: history) { Text(note).font(TTType.footnote) }
            }

            Section {
                row("Address", SettingsText.hubAddress(model.router.pairing))
            } header: {
                TTListSectionHeader("Hub")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.surfaceBase)
        // No title bar and no grouped-list gap: the header line sits right under the grabber (sync.html).
        .contentMargins(.top, TTSpace.s, for: .scrollContent)
        .toolbar(.hidden, for: .navigationBar)
        .task { await model.refreshNotificationAnswer() }
    }

    private func row(_ title: String, _ value: String, highlight: Color? = nil) -> some View {
        LabeledContent {
            Text(value)
                .font(TTType.rowTitle.monospacedDigit())
                .foregroundStyle(highlight ?? Color.textSecondary)
        } label: {
            Text(title).font(TTType.rowTitle)
        }
        .listRowBackground(Color.surfaceRaised)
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

/// The header line, most pressing first: quarantined points, an unreachable hub, waiting points, a
/// waiting deletion or operation, then "Everything is on the hub".
struct SyncHeadline: Equatable {
    enum Tone: Equatable { case ok, pending, error, neutral }

    let symbol: String
    let title: String
    let tone: Tone

    init(_ status: OutboxStatus?, history: HistoryFreshness?) {
        guard let status else {
            (symbol, title, tone) = ("arrow.triangle.2.circlepath", "Checking the outbox", .neutral)
            return
        }
        if status.quarantinedPoints > 0 || status.quarantinedOperations > 0 {
            let title = status.quarantinedPoints > 0
                ? "\(SyncText.points(status.quarantinedPoints)) quarantined" : "Upload quarantined"
            (symbol, self.title, tone) = ("exclamationmark.triangle.fill", title, .error)
        } else if history?.isSavedCopy == true {
            (symbol, title, tone) = ("wifi.slash", "Hub unreachable", .pending)
        } else if status.pendingPoints > 0 {
            (symbol, title, tone) = ("arrow.up.circle", "\(SyncText.points(status.pendingPoints)) waiting", .pending)
        } else if status.pendingDeletions > 0 {
            let noun = status.pendingDeletions == 1 ? "deletion" : "deletions"
            (symbol, title, tone) = ("arrow.up.circle", "\(status.pendingDeletions) \(noun) waiting", .pending)
        } else if status.queuedOperations > 0 {
            (symbol, title, tone) = ("arrow.up.circle", "Upload waiting", .pending)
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
        guard let status else { return "-" }
        switch status.queuedOperations {
        case 0: return "Empty"
        case 1: return "1 operation"
        case let count: return "\(count.formatted()) operations"
        }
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
            return "Quarantined points are kept on this phone and not sent. Diagnostics has the details."
        }
        if status.pendingPoints > 0 { return "Points stay on this phone until the hub confirms them." }
        return nil
    }

    static func deletionsNote(_ status: OutboxStatus?, history: HistoryFreshness?) -> String? {
        var notes: [String] = []
        if (status?.pendingDeletions ?? 0) > 0 { notes.append("A deletion shows as pending until the hub confirms it.") }
        if history?.isSavedCopy == true { notes.append("Showing saved history, hub unreachable.") }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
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
