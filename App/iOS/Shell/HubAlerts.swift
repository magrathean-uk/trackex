import Foundation
import Observation
import TrackexCore
import TrackexHubClient
import TrackexTracking

/// The alerts about the hub, which has no way of its own to say that it is off: the points have waited for a day, the
/// pairing is about to reach its longest life, and the hub no longer takes the pairing. Each comes once for what caused
/// it, also across relaunches, and is taken back when that ends. The first two are scheduled ahead, so they also come
/// while the app is suspended. One the system has not accepted stays pending and is tried again.
@MainActor @Observable
final class HubAlerts {
    static let outageKey = "shell.hubAlerts.outage"
    static let endingKey = "shell.hubAlerts.pairingEnds"
    static let endedKey = "shell.hubAlerts.pairingEnded"
    /// The identifiers of the alerts whose cause is noted above and which the system has not accepted yet.
    static let pendingKey = "shell.hubAlerts.pending"

    enum Identifier {
        static let uploads = "trackex.hub.uploads"
        static let pairingEnds = "trackex.hub.pairingEnds"
        static let pairingEnded = "trackex.hub.pairingEnded"
    }

    /// Points have waited for an unreachable hub for a day; the Settings badge counts it.
    private(set) var uploadsOverdue: Bool
    @ObservationIgnored private var outage: UploadOutage
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let centre: any WatchdogNotificationCentre
    /// The last request to the notification centre; each waits for the one before, so a removal never overtakes the
    /// alert it takes back.
    @ObservationIgnored private var request: Task<Void, Never>?
    /// The alerts being handed over now, each with the number of its newest request: an older answer says nothing.
    @ObservationIgnored private var posting: [String: Int] = [:]
    @ObservationIgnored private var posts = 0

    init(defaults: UserDefaults, centre: any WatchdogNotificationCentre, now: Date = Date()) {
        self.defaults = defaults
        self.centre = centre
        let kept = defaults.data(forKey: Self.outageKey).flatMap { try? JSONDecoder().decode(UploadOutage.self, from: $0) }
        outage = kept ?? UploadOutage()
        uploadsOverdue = outage.isOverdue(now: now)
    }

    /// The queue or the hub's reach changed.
    func noteUploads(_ status: OutboxStatus?, unreachableSince: Date?, now: Date = Date()) {
        let before = outage
        let change = outage.note(status: status, unreachableSince: unreachableSince, now: now)
        // Pending before the outage is saved: ending between the two leaves no outage, which the next note finds again.
        if case .schedule = change { setPending(Identifier.uploads, true) }
        if outage != before { defaults.set(try? JSONEncoder().encode(outage), forKey: Self.outageKey) }
        switch change {
        case .none: break
        case .schedule: post(Identifier.uploads, now: now)
        case .cancel: remove(Identifier.uploads)
        }
        let overdue = outage.isOverdue(now: now)
        if uploadsOverdue != overdue { uploadsOverdue = overdue }
        reconcile(now: now)
    }

    /// The pairing was read again.
    func notePairing(_ connection: HubConnectionState, now: Date = Date()) {
        defer { reconcile(now: now) }
        switch connection {
        case let .paired(credential):
            forgetEnded()
            if credential.atMaxLifetime { scheduleEnding(credential.expiresAt, now: now) } else { forgetEnding() }
        case .certificateChanged:
            break // The pairing is kept, and the next answer of the paired hub ends this.
        case .rePairRequired:
            forgetEnding()
            forgetOutage()
            guard !defaults.bool(forKey: Self.endedKey) else { return }
            setPending(Identifier.pairingEnded, true)
            defaults.set(true, forKey: Self.endedKey)
            post(Identifier.pairingEnded, now: now)
        case .unpaired:
            forgetEnding()
            forgetEnded()
            forgetOutage()
        }
    }

    /// Hands over again what the system has not accepted and whose cause still holds.
    func reconcile(now: Date = Date()) {
        for identifier in pending where posting[identifier] == nil { post(identifier, now: now) }
    }

    /// Waits for the requests made so far (tests).
    func settled() async { await request?.value }

    private func scheduleEnding(_ end: Date, now: Date) {
        guard defaults.object(forKey: Self.endingKey) as? Date != end else { return }
        setPending(Identifier.pairingEnds, true)
        defaults.set(end, forKey: Self.endingKey)
        post(Identifier.pairingEnds, now: now)
    }

    /// The alert for a cause that is noted; nil once the cause is gone.
    private func notification(_ identifier: String, now: Date) -> WatchdogNotification? {
        switch identifier {
        case Identifier.uploads:
            guard let since = outage.since else { return nil }
            let wait = since.addingTimeInterval(UploadOutage.delay).timeIntervalSince(now)
            return .init(
                identifier: identifier, reason: nil, title: "Uploads are waiting",
                body: "Points have not reached your hub for a day. Check that it is on.",
                trigger: wait > 0 ? .after(seconds: wait) : .immediate)
        case Identifier.pairingEnds:
            guard let end = defaults.object(forKey: Self.endingKey) as? Date else { return nil }
            let day = end.formatted(date: .long, time: .omitted)
            return .init(
                identifier: identifier, reason: nil, title: "Pair again soon",
                body: "This pairing with your hub ends on \(day). After that, new points stay on this iPhone until you pair again.",
                trigger: .after(seconds: max(1, end.addingTimeInterval(-PairingEnd.notice).timeIntervalSince(now))))
        case Identifier.pairingEnded:
            guard defaults.bool(forKey: Self.endedKey) else { return nil }
            return .init(
                identifier: identifier, reason: nil, title: "Pairing ended",
                body: "Your hub no longer accepts this iPhone. New points stay on this iPhone until you pair again.",
                trigger: .immediate)
        default:
            return nil
        }
    }

    private var pending: [String] { defaults.stringArray(forKey: Self.pendingKey) ?? [] }

    private func setPending(_ identifier: String, _ isPending: Bool) {
        var list = pending
        guard list.contains(identifier) != isPending else { return }
        if isPending { list.append(identifier) } else { list.removeAll { $0 == identifier } }
        if list.isEmpty { defaults.removeObject(forKey: Self.pendingKey) } else { defaults.set(list, forKey: Self.pendingKey) }
    }

    private func forgetEnding() {
        guard defaults.object(forKey: Self.endingKey) != nil else { return }
        defaults.removeObject(forKey: Self.endingKey)
        remove(Identifier.pairingEnds)
    }

    private func forgetEnded() {
        guard defaults.bool(forKey: Self.endedKey) else { return }
        defaults.removeObject(forKey: Self.endedKey)
        remove(Identifier.pairingEnded)
    }

    /// Without a pairing nothing can be uploaded, and that has an alert of its own.
    private func forgetOutage() {
        guard outage != UploadOutage() else { return }
        outage = UploadOutage()
        uploadsOverdue = false
        defaults.removeObject(forKey: Self.outageKey)
        remove(Identifier.uploads)
    }

    private func post(_ identifier: String, now: Date) {
        guard let alert = notification(identifier, now: now) else { return setPending(identifier, false) }
        posts += 1
        let number = posts
        posting[identifier] = number
        let centre = centre, before = request
        request = Task {
            await before?.value
            let result = await centre.scheduleReporting(alert)
            // A removal or a newer request came meanwhile.
            guard posting[identifier] == number else { return }
            posting[identifier] = nil
            if case .scheduled = result { setPending(identifier, false) }
        }
    }

    private func remove(_ identifier: String) {
        posting[identifier] = nil
        setPending(identifier, false)
        let centre = centre, before = request
        request = Task {
            await before?.value
            await centre.remove(identifiers: [identifier])
        }
    }
}

/// The end of a pairing that can no longer renew itself, shown for its last two weeks.
enum PairingEnd {
    static let notice: TimeInterval = 14 * 24 * 3600

    /// The day the pairing ends, once that is near; nil while it renews itself or is not there.
    static func near(_ pairing: PairingState?, now: Date = Date()) -> Date? {
        guard case let .paired(credential)? = pairing, credential.atMaxLifetime,
              credential.expiresAt.timeIntervalSince(now) <= notice else { return nil }
        return credential.expiresAt
    }

    /// The line on the card over the map; the button beside it says Pair Again.
    static func cardText(_ end: Date) -> String {
        "Your pairing ends on \(end.formatted(date: .abbreviated, time: .omitted))."
    }
}
