import Foundation
import TrackexWatchSync

/// What the phone's Watch screen says about the watch, from the last context the phone received: the state
/// in plain words, when the phone last heard from the watch and how many groups of points the watch has sent
/// that the phone has not saved yet. The phone does not know the watch's mode, its unsealed points or how the
/// watch is now, so the words depend on the last state alone and say how old it is. This file
/// is also linked into the iPhone app (`App/iOS/Watch/WatchPhoneStatus.swift`) and the host tests.
struct WatchPhoneStatus: Equatable {
    let state: WatchState
    let lastContact: Date
    /// Batches the watch has sent or sealed that the phone has not committed yet: the watch's last sequence
    /// less the phone's acknowledged one. Nil when the phone could not read its acknowledged sequence, which
    /// is not the same as none. Points the watch has not sealed yet are in no batch and are not counted.
    let batchesWaiting: Int?

    /// How long without word from the watch before its last state is no longer taken as current.
    static let staleAfter: TimeInterval = 12 * 3600

    init(state: WatchState, lastContact: Date, lastSeq: Int, ackedSeq: Int?) {
        self.state = state
        self.lastContact = lastContact
        batchesWaiting = ackedSeq.map { max(lastSeq - $0, 0) }
    }

    init(_ context: ReceivedWatchContext, ackedSeq: Int?) {
        self.init(state: context.state, lastContact: context.receivedAt, lastSeq: context.lastSeq, ackedSeq: ackedSeq)
    }

    var stateWord: String {
        switch state {
        case .full: "Tracking"
        case .zoneSleep: "In a zone, resting"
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

    /// The last state is old: nothing since says the watch is still doing it.
    func isStale(now: Date = Date()) -> Bool { now.timeIntervalSince(lastContact) > Self.staleAfter }

    /// The state word, marked as the last known one when the last contact is old.
    func stateText(now: Date = Date()) -> String {
        isStale(now: now) ? "\(stateWord), last known" : stateWord
    }

    /// An amber line when the watch should be tracking by its last word but has been silent for a long time.
    func staleLine(now: Date = Date()) -> String? {
        guard isStale(now: now), !needsReArm, state == .dormant || state == .full || state == .zoneSleep else { return nil }
        let hours = Int(now.timeIntervalSince(lastContact) / 3600)
        return "No word from the watch for \(hours) hours. It may not be tracking."
    }

    static let needsReArmLine = "The watch restarted and is not tracking. Open Trackex on the watch and tap Re-arm."

    static let noContact = "No word from the watch yet. Open Trackex on the watch."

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

    /// The time of day for a contact today, otherwise the day, month and time.
    func contactText(now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(lastContact, inSameDayAs: now) {
            return lastContact.formatted(date: .omitted, time: .shortened)
        }
        return lastContact.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
