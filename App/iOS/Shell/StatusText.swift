import Foundation
import SwiftUI
import TrackexCore
import TrackexUI

/// Everything the Settings status rows read. The tracking card, the Upload details row and its page build
/// these from the same sources, so they never disagree.
/// A nil value is unknown, never zero or a success.
struct StatusInputs: Equatable {
    var outbox: OutboxStatus?
    var history: HistoryFreshness?
    /// The Location setting; nil until it was read.
    var location: LocationSetting?
    var pairingLoss: PairingLoss?
    var notificationsAllowed = true
    /// Groups of points the watch has sent or sealed that this phone has not saved; nil when unknown.
    var watchBatchesWaiting: Int?

    /// Why tracking is stopped, from the Location setting; nil while it runs or is unknown.
    var stopCause: MapStopCause? { location.flatMap(MapStopCause.init) }
}

/// The one Status priority (docs/design/DESIGN.md, "Status"): the first known condition wins. Tracking
/// stopped, held-back uploads, a lost pairing, saved history, waiting points, deletions or operations, points
/// the watch holds that this phone has not saved (#161), refused notifications, then the unknown states, and
/// only then the empty phone queue.
struct StatusHeadline: Equatable {
    enum Tone: Equatable { case ok, pending, error, neutral }

    /// Which condition leads; the map's Status button and the sheet's actions follow it.
    enum Cause: Equatable {
        case trackingStopped
        case heldBack
        case pairingLost
        case savedHistory
        /// The map shows routes it cannot vouch for: a failed refresh, a partial reply or a missing tile (#292).
        case historyUncertain
        case waiting
        case notificationsOff
        case unknown
        case ok
    }

    let symbol: String
    let title: String
    /// One or two words for the Settings Upload details row, which must fit on one line beside its title
    /// (item 3). The page header and VoiceOver keep `title`.
    let short: String
    let tone: Tone
    let cause: Cause

    init(_ inputs: StatusInputs) {
        self.init(
            inputs.outbox, history: inputs.history, stopped: inputs.stopCause,
            trackingKnown: inputs.location != nil, pairingLoss: inputs.pairingLoss,
            notificationsAllowed: inputs.notificationsAllowed, watchBatchesWaiting: inputs.watchBatchesWaiting)
    }

    init(
        _ status: OutboxStatus?, history: HistoryFreshness?, stopped: MapStopCause? = nil, trackingStopped: Bool = false,
        trackingKnown: Bool = true, pairingLoss: PairingLoss? = nil, notificationsAllowed: Bool = true,
        watchBatchesWaiting: Int? = nil
    ) {
        if stopped != nil || trackingStopped {
            (symbol, title, short, tone, cause) = ("location.slash.fill", "Tracking stopped", "Stopped", .error, .trackingStopped)
        } else if let held = Self.heldBack(status) {
            self = held
        } else if let pairingLoss {
            // The saved copy is on screen because there is no pairing, not because the hub is down.
            (symbol, title, short, tone, cause) = (
                "link.badge.plus", pairingLoss.headline, pairingLoss == .notPaired ? "Not paired" : "Pair again", .pending,
                .pairingLost)
        } else if let history, history.isSavedCopy {
            let reason = history.cause ?? .unreachable
            let phrase = reason.statusPhrase
            (symbol, title, short, tone, cause) = (
                reason.symbolName, phrase.prefix(1).uppercased() + phrase.dropFirst(), Self.savedShort(reason), .pending,
                .savedHistory)
        } else if let waiting = Self.waiting(status) {
            self = waiting
        } else if let count = watchBatchesWaiting, count > 0 {
            // The phone queue is empty, but the hub cannot have what the phone has not saved yet.
            (symbol, title, short, tone, cause) = ("applewatch", SyncText.watchWaiting, "Waiting", .pending, .waiting)
        } else if !notificationsAllowed {
            (symbol, title, short, tone, cause) = ("bell.slash", "Notifications are off", "Alerts off", .pending, .notificationsOff)
        } else {
            self = Self.quiet(status, history: history, trackingKnown: trackingKnown)
        }
    }

    private init(_ symbol: String, _ title: String, _ short: String, _ tone: Tone, _ cause: Cause) {
        self.symbol = symbol
        self.title = title
        self.short = short
        self.tone = tone
        self.cause = cause
    }

    private static func heldBack(_ status: OutboxStatus?) -> StatusHeadline? {
        guard let status, status.quarantinedPoints > 0 || status.quarantinedOperations > 0 else { return nil }
        let title = status.quarantinedPoints > 0
            ? "\(SyncText.points(status.quarantinedPoints)) not sent" : "An upload was not sent"
        return StatusHeadline("exclamationmark.triangle.fill", title, "Not sent", .error, .heldBack)
    }

    /// Waiting points first, then deletions, then any other queued operation.
    private static func waiting(_ status: OutboxStatus?) -> StatusHeadline? {
        guard let status else { return nil }
        if status.pendingPoints > 0 {
            return StatusHeadline(
                "arrow.up.circle", "\(SyncText.points(status.pendingPoints)) waiting", "Waiting", .pending, .waiting)
        }
        if status.pendingDeletions > 0 {
            let noun = status.pendingDeletions == 1 ? "deletion" : "deletions"
            return StatusHeadline("arrow.up.circle", "\(status.pendingDeletions) \(noun) waiting", "Waiting", .pending, .waiting)
        }
        if status.queuedOperations > 0 { return StatusHeadline("arrow.up.circle", "Upload waiting", "Waiting", .pending, .waiting) }
        return nil
    }

    /// Nothing to report: still checking something, or everything is on the hub.
    private static func quiet(_ status: OutboxStatus?, history: HistoryFreshness?, trackingKnown: Bool) -> StatusHeadline {
        let checking = "arrow.triangle.2.circlepath"
        if status == nil { return StatusHeadline(checking, "Checking the outbox", "Checking", .neutral, .unknown) }
        if !trackingKnown { return StatusHeadline(checking, "Checking tracking", "Checking", .neutral, .unknown) }
        // Nothing to send, but the map has not heard from the hub, so do not claim it is all there.
        if history == nil { return StatusHeadline(checking, "Nothing waiting to upload", "Checking", .neutral, .unknown) }
        // An empty queue says nothing about the map: a failed refresh, a partial reply or a missing tile still counts.
        if let title = history?.headline {
            return StatusHeadline("exclamationmark.triangle", title, "Check map", .pending, .historyUncertain)
        }
        // Up to date needs the hub's complete answer; a hub reading with no confirmed time is still being checked.
        if history?.isConfirmedComplete != true { return StatusHeadline(checking, "Checking history", "Checking", .neutral, .unknown) }
        return StatusHeadline("checkmark.circle.fill", "Up to date", "Up to date", .ok, .ok)
    }

    /// The short word while a saved copy shows: offline, catching up, or a pairing to redo.
    private static func savedShort(_ cause: HistoryCacheCause) -> String {
        switch cause {
        case .unreachable: "Offline"
        case .slow: "Catching up"
        case .notPaired: "Not paired"
        case .unauthorized, .pinMismatch: "Pair again"
        case .recoveryHeld: "History held"
        }
    }

    var colour: Color {
        switch tone {
        case .ok: MagraColor.success
        case .pending: MagraColor.warning
        case .error: MagraColor.danger
        case .neutral: MagraColor.text2
        }
    }
}

/// The Status sheet's values and notes, worded as in the mockup.
enum SyncText {
    static func points(_ count: Int) -> String {
        count == 1 ? "1 point" : "\(count.formatted()) points"
    }

    static func count(_ value: Int?) -> String {
        value.map { $0.formatted() } ?? "Unavailable"
    }

    static func queue(_ status: OutboxStatus?) -> String {
        SettingsText.queue(status)
    }

    /// The headline while the watch holds points this phone has not saved, and the Upload details note.
    static let watchWaiting = "Points waiting from the watch"

    /// The recovery step under that headline. After a reset this phone lost its record of what it saved, and only
    /// a Watch app that reports its floor (schema 2) can restore it, on its next report.
    static let watchWaitingNote = "If this does not clear, update Trackex on your Apple Watch, then use Stop and Turn On Tracking there."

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

    /// The Last upload reading: the local time today, a short date earlier, "Never" when known never and
    /// "Unavailable" when unknown.
    static func lastUploadReading(_ status: OutboxStatus?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let status else { return "Unavailable" }
        guard let date = status.lastUploadAt else { return "Never" }
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// What VoiceOver reads for the Last upload reading: the full date and time.
    static func lastUploadSpoken(_ status: OutboxStatus?) -> String {
        guard let status else { return "Unknown" }
        guard let date = status.lastUploadAt else { return "Never" }
        return date.formatted(date: .complete, time: .shortened)
    }

    static func history(_ history: HistoryFreshness?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let history else { return "Not loaded" }
        return history.reading { moment($0, now: now, calendar: calendar) }
    }

    /// The line under the History reading: what was last confirmed and what is uncertain; nil when complete.
    static func historyDetail(_ history: HistoryFreshness?, now: Date = .now, calendar: Calendar = .current) -> String? {
        history?.detail { moment($0, now: now, calendar: calendar) }
    }

    /// The Upload details disclosure's short summary.
    static func uploadSummary(_ status: OutboxStatus?, history: HistoryFreshness?) -> String {
        if hasHeldBack(status) { return "Not sent" }
        guard let history else { return "History not loaded" }
        let reading = history.reading { moment($0, now: .now, calendar: .current) }
        return history.uncertainty == nil && history.lastConfirmedAt != nil ? "History \(reading.lowercased())" : reading
    }

    /// Shown while `AppModel.hubUnreachable`. The VPN is mentioned only where the hub is not on a local network.
    static func hubUnreachable(pairing: PairingState?) -> String {
        var local: Bool?
        if case let .paired(credential)? = pairing, let host = credential.hubURL.host() {
            local = ConnectionTest.isLocalNetworkHost(host)
        }
        return UploadBreakdown.unreachableNote(hubIsLocal: local)
    }

    static func uploadNote(_ status: OutboxStatus?) -> String? {
        guard let status else { return nil }
        if status.quarantinedPoints > 0 || status.quarantinedOperations > 0 {
            return "The hub refused some uploads. They stay on this phone. Refused day and area deletions are not sent again."
        }
        if status.pendingPoints > 0 { return "Points stay on this phone until the hub confirms them." }
        return nil
    }

    /// The Settings Upload details row (N7): the headline's short word, with the count it is about when that
    /// count is not zero, so the waiting, unsent and deletion counters need no rows of their own.
    static func uploadRowValue(_ status: OutboxStatus?, headline: StatusHeadline) -> String {
        guard let status else { return headline.short }
        switch headline.cause {
        case .heldBack where status.quarantinedPoints > 0:
            return "\(status.quarantinedPoints.formatted()) not sent"
        case .waiting where status.pendingPoints > 0:
            return "\(status.pendingPoints.formatted()) waiting"
        case .waiting where status.pendingDeletions > 0:
            return status.pendingDeletions == 1 ? "1 deletion waiting" : "\(status.pendingDeletions.formatted()) deletions waiting"
        default:
            return headline.short
        }
    }

    static func hasHeldBack(_ status: OutboxStatus?) -> Bool {
        (status?.quarantinedPoints ?? 0) > 0 || (status?.quarantinedOperations ?? 0) > 0
    }

    /// Send again requeues held-back points and refused import undos; a held-back day or area deletion is never replayed.
    static func canSendAgain(_ status: OutboxStatus?) -> Bool {
        (status?.quarantinedPoints ?? 0) > 0 || (status?.quarantinedUndos ?? 0) > 0
    }

    /// Why each upload or deletion was held back.
    static func heldBackReason(_ status: OutboxStatus?) -> String? {
        guard let reasons = status?.quarantineReasons, !reasons.isEmpty else { return nil }
        return reasons.map { reason in
            switch reason {
            case "input_recovery_unproved": "Waiting for the hub to prove it can accept this upload"
            case "history_recovery_changed": "Hub history changed before the request could be verified"
            default: reason
            }
        }.joined(separator: ", ")
    }

    /// "2 operations" for the held-back operations row.
    static func operations(_ count: Int?) -> String {
        guard let count else { return "Unavailable" }
        return count == 1 ? "1 operation" : "\(count.formatted()) operations"
    }

    /// What VoiceOver says for the Send again button.
    static func sendAgainLabel(_ status: OutboxStatus?) -> String {
        guard let status, status.quarantinedPoints > 0 else { return "Send the unsent uploads again" }
        return "Send \(points(status.quarantinedPoints)) again"
    }

    static func mapNote(history: HistoryFreshness?, pairingLoss: PairingLoss? = nil) -> String? {
        guard let history else { return nil }
        if !history.isSavedCopy { return historyDetail(history) }
        if pairingLoss != nil || history.cause?.needsPairing == true { return "Showing saved history." }
        return history.hubIsCatchingUp ? "Showing saved history while the hub catches up." : "Showing saved history, hub unreachable."
    }

    /// "9:38" today, "yesterday 18:12", otherwise the abbreviated date and time.
    static func moment(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday \(time)"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// The hub and upload values as text.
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
            // The date is not a deadline while the pairing renews itself (A4); it shows only on the Hub page.
            guard credential.atMaxLifetime else { return "Paired" }
            return "Pair again before \(credential.expiresAt.formatted(date: .abbreviated, time: .omitted))"
        }
    }

    /// The Hub page's note under the pairing: when it renews, or the date it can no longer renew past.
    static func pairingNote(_ pairing: PairingState?) -> String? {
        guard case let .paired(credential)? = pairing else { return nil }
        let until = credential.expiresAt.formatted(date: .abbreviated, time: .omitted)
        // At its longest life the Pairing row already says "Pair again before <date>"; no note repeats it.
        if credential.atMaxLifetime { return nil }
        return "Renews while in use. Current term ends \(until)."
    }

    /// The hub address with break opportunities after its separators only, so it never wraps inside a number.
    static func wrappableAddress(_ address: String) -> String {
        var out = ""
        for character in address {
            out.append(character)
            if "./:".contains(character) { out.append("\u{200B}") }
        }
        return out
    }

    static func lastUpload(_ status: OutboxStatus?) -> String {
        guard let status else { return "Unavailable" }
        return status.lastUploadAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never"
    }

    static func queue(_ status: OutboxStatus?) -> String {
        guard let status else { return "Unavailable" }
        let items = status.queuedOperations == 1 ? "1 item" : "\(status.queuedOperations) items"
        return "\(items), \(status.pendingPoints) points"
    }
}
