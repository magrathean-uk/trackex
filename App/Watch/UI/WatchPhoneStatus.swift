import Foundation
import TrackexWatchSync

/// What the phone's Watch screen says about the watch, from the last context the phone received: the state
/// in plain words, when the phone last heard from the watch and how many batches the watch still holds. The
/// phone does not know the watch's mode or its point count, so the words depend on the state alone. This file
/// is also linked into the iPhone app (`App/iOS/Watch/WatchPhoneStatus.swift`) and the host tests.
struct WatchPhoneStatus: Equatable {
    let state: WatchState
    let lastContact: Date
    /// Batches the watch has sent or sealed that the phone has not committed yet: the watch's last sequence
    /// less the phone's acknowledged one.
    let batchesWaiting: Int

    init(state: WatchState, lastContact: Date, lastSeq: Int, ackedSeq: Int) {
        self.state = state
        self.lastContact = lastContact
        batchesWaiting = max(lastSeq - ackedSeq, 0)
    }

    init(_ context: ReceivedWatchContext, ackedSeq: Int) {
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

    static let needsReArmLine = "The watch restarted and is not tracking. Open Trackex on the watch and tap Re-arm."

    static let noContact = "No word from the watch yet. Open Trackex on the watch."

    var batchesText: String {
        switch batchesWaiting {
        case 0: "None"
        case 1: "1 batch"
        default: "\(batchesWaiting.formatted()) batches"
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
