import Foundation
import SwiftUI
import TrackexCore
import TrackexUI

/// Everything the Status decision reads (docs/design/DESIGN.md, "Status"). The map's Status button, its
/// stop row and the Status sheet all build one of these from the same sources, so they never disagree.
/// A nil value is unknown, never zero or a success.
struct StatusInputs: Equatable {
    var outbox: OutboxStatus?
    var history: HistoryFreshness?
    /// The Location setting; nil until it was read.
    var location: LocationSetting?
    var pairingLoss: PairingLoss?
    var notificationsAllowed = true

    /// Why tracking is stopped, from the Location setting; nil while it runs or is unknown.
    var stopCause: MapStopCause? { location.flatMap(MapStopCause.init) }
}

/// The one Status priority (docs/design/DESIGN.md, "Status"): the first known condition wins. Tracking
/// stopped, held-back uploads, a lost pairing, saved history, waiting points, deletions or operations,
/// refused notifications, then the unknown states, and only then "Everything is on the hub".
struct StatusHeadline: Equatable {
    enum Tone: Equatable { case ok, pending, error, neutral }

    /// Which condition leads; the map's Status button and the sheet's actions follow it.
    enum Cause: Equatable {
        case trackingStopped
        case heldBack
        case pairingLost
        case savedHistory
        case waiting
        case notificationsOff
        case unknown
        case ok
    }

    let symbol: String
    let title: String
    let tone: Tone
    let cause: Cause

    init(_ inputs: StatusInputs) {
        self.init(
            inputs.outbox, history: inputs.history, stopped: inputs.stopCause,
            trackingKnown: inputs.location != nil, pairingLoss: inputs.pairingLoss,
            notificationsAllowed: inputs.notificationsAllowed)
    }

    init(
        _ status: OutboxStatus?, history: HistoryFreshness?, stopped: MapStopCause? = nil, trackingStopped: Bool = false,
        trackingKnown: Bool = true, pairingLoss: PairingLoss? = nil, notificationsAllowed: Bool = true
    ) {
        if stopped != nil || trackingStopped {
            (symbol, title, tone, cause) = ("location.slash.fill", "Tracking stopped", .error, .trackingStopped)
        } else if let held = Self.heldBack(status) {
            self = held
        } else if let pairingLoss {
            // The saved copy is on screen because there is no pairing, not because the hub is down.
            (symbol, title, tone, cause) = ("link.badge.plus", pairingLoss.headline, .pending, .pairingLost)
        } else if let history, history.isSavedCopy {
            let reason = history.cause ?? .unreachable
            let phrase = reason.statusPhrase
            (symbol, title, tone, cause) = (reason.symbolName, phrase.prefix(1).uppercased() + phrase.dropFirst(), .pending, .savedHistory)
        } else if let waiting = Self.waiting(status) {
            self = waiting
        } else if !notificationsAllowed {
            (symbol, title, tone, cause) = ("bell.slash", "Notifications are off", .pending, .notificationsOff)
        } else {
            self = Self.quiet(status, history: history, trackingKnown: trackingKnown)
        }
    }

    private init(_ symbol: String, _ title: String, _ tone: Tone, _ cause: Cause) {
        self.symbol = symbol
        self.title = title
        self.tone = tone
        self.cause = cause
    }

    private static func heldBack(_ status: OutboxStatus?) -> StatusHeadline? {
        guard let status, status.quarantinedPoints > 0 || status.quarantinedOperations > 0 else { return nil }
        let title = status.quarantinedPoints > 0
            ? "\(SyncText.points(status.quarantinedPoints)) held back" : "An upload was held back"
        return StatusHeadline("exclamationmark.triangle.fill", title, .error, .heldBack)
    }

    /// Waiting points first, then deletions, then any other queued operation.
    private static func waiting(_ status: OutboxStatus?) -> StatusHeadline? {
        guard let status else { return nil }
        if status.pendingPoints > 0 {
            return StatusHeadline("arrow.up.circle", "\(SyncText.points(status.pendingPoints)) waiting", .pending, .waiting)
        }
        if status.pendingDeletions > 0 {
            let noun = status.pendingDeletions == 1 ? "deletion" : "deletions"
            return StatusHeadline("arrow.up.circle", "\(status.pendingDeletions) \(noun) waiting", .pending, .waiting)
        }
        if status.queuedOperations > 0 { return StatusHeadline("arrow.up.circle", "Upload waiting", .pending, .waiting) }
        return nil
    }

    /// Nothing to report: still checking something, or everything is on the hub.
    private static func quiet(_ status: OutboxStatus?, history: HistoryFreshness?, trackingKnown: Bool) -> StatusHeadline {
        let checking = "arrow.triangle.2.circlepath"
        if status == nil { return StatusHeadline(checking, "Checking the outbox", .neutral, .unknown) }
        if !trackingKnown { return StatusHeadline(checking, "Checking tracking", .neutral, .unknown) }
        // Nothing to send, but the map has not heard from the hub, so do not claim it is all there.
        if history == nil { return StatusHeadline(checking, "Nothing waiting to upload", .neutral, .unknown) }
        return StatusHeadline("checkmark.circle.fill", "Everything is on the hub", .ok, .ok)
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

/// What the map's trailing Status cell shows: a neutral ellipsis, or the headline's glyph and a short word
/// while an issue other than a stop leads (the stop row carries a stop).
struct StatusButtonLabel: Equatable {
    /// Nil for the neutral ellipsis.
    let word: String?
    let symbol: String
    let tone: StatusHeadline.Tone
    /// The full cause and count VoiceOver reads after "Status"; empty while healthy.
    let accessibilityValue: String
    /// True while the word names the saved copy (`map.stale`).
    let isSavedCopy: Bool

    init(_ inputs: StatusInputs) {
        let headline = StatusHeadline(inputs)
        var word: String?
        switch headline.cause {
        case .heldBack: word = "Held back"
        case .pairingLost: word = "Pair"
        case .savedHistory:
            let waiting = inputs.outbox?.pendingPoints ?? 0
            word = waiting > 0 ? "Saved copy \u{00B7} \(waiting.formatted())" : "Saved copy"
        case .waiting: word = "Waiting"
        case .notificationsOff: word = "Alerts off"
        case .trackingStopped, .unknown, .ok: word = nil
        }
        self.word = word
        symbol = word == nil ? "ellipsis" : headline.symbol
        tone = word == nil ? .neutral : headline.tone
        isSavedCopy = headline.cause == .savedHistory
        var value = word == nil ? "" : headline.title
        if headline.cause == .savedHistory, let waiting = inputs.outbox?.pendingPoints, waiting > 0 {
            value += ", \(SyncText.points(waiting)) waiting"
        }
        accessibilityValue = value
    }
}

/// The Status sheet's values and notes, worded as in the mockup.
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

    /// The Last upload reading: the local time today, a short date earlier, "Never" when known never and a
    /// dash when unknown.
    static func lastUploadReading(_ status: OutboxStatus?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let status else { return "-" }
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
        if history.isSavedCopy { return "Saved copy" }
        return "Updated \(moment(history.fetchedAt, now: now, calendar: calendar))"
    }

    /// The Upload details disclosure's short summary.
    static func uploadSummary(_ status: OutboxStatus?, history: HistoryFreshness?) -> String {
        if hasHeldBack(status) { return "Held back" }
        guard let history else { return "History not loaded" }
        if history.isSavedCopy { return "Saved copy" }
        return "History updated \(moment(history.fetchedAt, now: .now, calendar: .current))"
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

    /// Send again requeues held-back points; held-back operations without points (deletions) are never replayed.
    static func canSendAgain(_ status: OutboxStatus?) -> Bool {
        (status?.quarantinedPoints ?? 0) > 0
    }

    /// The hub's own reasons for what it refused, each once; nil when none were kept.
    static func heldBackReason(_ status: OutboxStatus?) -> String? {
        guard let reasons = status?.quarantineReasons, !reasons.isEmpty else { return nil }
        return reasons.joined(separator: ", ")
    }

    /// "2 operations" for the held-back operations row.
    static func operations(_ count: Int?) -> String {
        guard let count else { return "-" }
        return count == 1 ? "1 operation" : "\(count.formatted()) operations"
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
