import Foundation
import TrackexWatchSync

/// What the phone's Watch screen says about the watch, from the last context the phone received: the state
/// in plain words, when the watch last reported a change, when the phone last heard anything from it and how
/// many groups of points the watch has sent that the phone has not saved yet. The phone does not know the
/// watch's mode, its unsealed points or how the watch is now. This file is also linked into the iPhone app
/// (`App/iOS/Watch/WatchPhoneStatus.swift`) and the host tests.
///
/// The watch sends its context only when its state or batch counters change, so an armed, idle watch can go
/// many hours without a report while it is healthy. The last report is therefore not a last-seen time:
/// `lastHeard` is the watch's own send time of its latest ping or batch. A context carries no send time and may
/// have been queued for hours, so its receipt never counts as heard. Only a watch that should be sending
/// points (tracking, or resting in a zone) is flagged when it has been silent for long or for an unknown time.
struct WatchPhoneStatus: Equatable {
    let state: WatchState
    /// When the phone received the watch's last context: the last change of its state or counts.
    let lastReport: Date
    /// When the watch last sent anything dated; nil when the phone has nothing dated from it.
    let lastHeard: Date?
    /// Batches the watch has sent or sealed that the phone has not committed yet: the watch's last sequence
    /// less the phone's acknowledged one. Nil when the phone could not read its acknowledged sequence, which
    /// is not the same as none. Points the watch has not sealed yet are in no batch and are not counted.
    let batchesWaiting: Int?

    /// How long without word from a tracking watch before its last state is no longer taken as current.
    static let staleAfter: TimeInterval = 12 * 3600

    init(state: WatchState, lastReport: Date, lastHeard: Date? = nil, lastSeq: Int, ackedSeq: Int?) {
        self.state = state
        self.lastReport = lastReport
        self.lastHeard = lastHeard
        batchesWaiting = ackedSeq.map { max(lastSeq - $0, 0) }
    }

    init(_ context: ReceivedWatchContext, ackedSeq: Int?) {
        self.init(
            state: context.state, lastReport: context.receivedAt, lastHeard: context.heardAt,
            lastSeq: context.lastSeq, ackedSeq: ackedSeq)
    }

    var stateWord: String {
        switch state {
        case .full: "Tracking"
        case .zoneSleep: "In a zone"
        case .dormant: "Armed"
        case .needsReArm: "Needs re-arming"
        case .stopped: "Stopped"
        case .idle: "Not tracking"
        }
    }

    /// The same SF Symbols as the watch screen.
    var glyph: String {
        switch state {
        case .full: "location.fill"
        case .zoneSleep: "moon.fill"
        case .dormant: "location"
        case .needsReArm: "exclamationmark.circle.fill"
        case .stopped, .idle: "location.slash"
        }
    }

    var needsReArm: Bool { state == .needsReArm }

    /// The last state is old: the watch said it was tracking or resting in a zone, both of which send points
    /// or reports, and nothing dated has come for long. An armed, stopped or idle watch is quiet by design.
    func isStale(now: Date = Date()) -> Bool {
        guard state == .full || state == .zoneSleep else { return false }
        guard let lastHeard else { return true }
        return now.timeIntervalSince(lastHeard) > Self.staleAfter
    }

    /// The state word, marked as the last known one when a tracking watch has been silent for long.
    func stateText(now: Date = Date()) -> String {
        isStale(now: now) ? "\(stateWord), last known" : stateWord
    }

    /// When a tracking or zone-resting report becomes a last known one; nil for a state that is quiet by design.
    /// A report with no dated word from the watch is already past it.
    var staleAt: Date? {
        guard state == .full || state == .zoneSleep, let lastHeard else { return nil }
        return lastHeard.addingTimeInterval(Self.staleAfter)
    }

    /// Keeps a row that shows this report truthful while nothing new arrives: `show` gets the time now, and the
    /// time again just after the report becomes a last known one. It waits for that moment in one piece, so
    /// nothing polls, and says nothing more once its task is cancelled, by leaving the screen or a newer report.
    @MainActor
    func follow(
        now: @MainActor () -> Date = { Date() },
        wait: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        show: @MainActor (Date) -> Void
    ) async {
        show(now())
        // Again if the clock was set back meanwhile and the moment is still ahead.
        while let staleAt, !isStale(now: now()) {
            do { try await wait(staleAt.timeIntervalSince(now()) + 1) } catch { return }
            guard !Task.isCancelled else { return }
            show(now())
        }
    }

    /// The Settings row value: the same words as the detail's State row, so the two never disagree about
    /// whether the state is current. The times live on the Watch page.
    func rowText(now: Date = Date()) -> String { stateText(now: now) }

    /// An amber line when the watch should be tracking by its last word but has been silent for a long time.
    func staleLine(now: Date = Date()) -> String? {
        guard isStale(now: now) else { return nil }
        guard let lastHeard else { return Self.unheardLine }
        let hours = Int(now.timeIntervalSince(lastHeard) / 3600)
        return "Not heard from the watch for \(hours) hours. It may not be tracking."
    }

    static let needsReArmLine = "The watch restarted and is not tracking. Open Trackex on the watch and tap Re-arm."

    /// What the watch app does, for the phone's Watch page (A5).
    static let about = "The watch records when you leave this iPhone behind."

    static let noContact = "Not heard from the watch yet. Open Trackex on the watch once to connect it."

    static let unheardLine = "Not heard from the watch lately. It may not be tracking."

    static let reportTitle = "Last report"

    static let heardTitle = "Last heard from watch"

    /// The row title: it counts what the watch has sent that is not saved here yet, nothing more.
    static let batchesTitle = "Sent, not yet saved"

    /// Said under the row, because the count cannot include what the watch has not sent yet.
    static let batchesNote = "Recent points may still be on the watch. They are counted once the watch sends them."

    var batchesText: String {
        switch batchesWaiting {
        case nil: "Unknown"
        case 0?: "None known"
        case 1?: "1 group of points"
        case let count?: "\(count.formatted()) groups of points"
        }
    }

    /// When the watch last reported a change.
    func reportText(now: Date = Date(), calendar: Calendar = .current) -> String {
        Self.time(lastReport, now: now, calendar: calendar)
    }

    /// When the watch last sent anything dated, Unknown when nothing has come.
    func heardText(now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let lastHeard else { return "Unknown" }
        return Self.time(lastHeard, now: now, calendar: calendar)
    }

    /// The time of day for a moment today, otherwise the day, month and time.
    static func time(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
