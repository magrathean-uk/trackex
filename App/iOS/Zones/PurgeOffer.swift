import Foundation
import Observation
import TrackexCore

/// The purge offer shown after a zone is saved over more ground than before, and what became of it.
struct PurgeOffer: Equatable, Identifiable {
    enum Outcome: Equatable {
        case offered
        /// Accepted; the deletion is being issued.
        case removing
        /// Removed on the phone; the hub has not confirmed yet.
        case pending(phone: Int)
        case confirmed(phone: Int, hub: Int)
        case quarantined(phone: Int, code: String)
        case failed

        /// Points the owner asked to delete are still held somewhere.
        var needsAttention: Bool {
            switch self {
            case .quarantined, .failed: true
            case .offered, .removing, .pending, .confirmed: false
            }
        }
    }

    /// The zone's id: a zone has one offer at a time.
    let id: UUID
    var zoneName: String
    var circle: ZoneCircle
    var outcome: Outcome
    /// The deletion this offer started, so a pending result can be followed again on return to the screen.
    var ticket: DeletionID?

    var summary: String {
        switch outcome {
        case .offered:
            return "Delete the points already inside \(zoneName)? Deleting removes them from this phone and from your hub, "
                + "and this cannot be undone. If you keep them, they stay stored, on your hub too if already sent, "
                + "and are only hidden while the zone exists."
        case .removing: return "Deleting the points"
        case let .pending(phone):
            return "Deleted \(phone) here. The hub deletes them when next reachable, so keep Trackex installed until then."
        case let .confirmed(phone, hub): return "Deleted \(phone) here and \(hub) on the hub."
        // The hub's reason code goes to the log, not the screen.
        case let .quarantined(phone, _):
            return "Deleted \(phone) here. The hub did not accept the request, so the points there are still held."
        case .failed: return "Could not delete the points. They are kept, hidden while the zone exists."
        }
    }
}

/// The question the alert shows. Its buttons act on it, so it is never exchanged for another while the alert is up: the
/// alert closes first and the open question is put afterwards.
struct PurgeQuestion {
    private(set) var shown: PurgeOffer?

    /// The open question changed. True when the alert had to close and `ask` is due once it has.
    mutating func follow(_ open: PurgeOffer?) -> Bool {
        guard open != shown else { return false }
        let wasUp = shown != nil
        shown = wasUp ? nil : open
        return wasUp && open != nil
    }

    /// The alert closed, by a button or by itself.
    mutating func closed() { shown = nil }

    /// Puts the open question, unless one is up.
    mutating func ask(_ open: PurgeOffer?) {
        if shown == nil { shown = open }
    }
}

/// The purge offers and their results, one per zone, kept apart from the editor so they outlive it: leaving Zones
/// and returning shows a pending or refused purge again instead of forgetting it. A question still open when the
/// app ends is kept in `defaults` by its zone's id alone, so the next visit to Zones asks it again. One per
/// installation (`shared`): a reset retires it. A test makes its own, by default without the kept part.
@MainActor
@Observable
final class PurgeOfferKeeper {
    private(set) static var shared = PurgeOfferKeeper(defaults: .standard)
    static let unansweredKey = "zones.unansweredPurgeOffers"

    private(set) var offers: [PurgeOffer] = []
    @ObservationIgnored private var watchers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let defaults: UserDefaults?
    /// The installation this keeper belonged to was erased: it holds nothing and takes nothing any more.
    @ObservationIgnored private var retired = false

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
    }

    /// Reset Trackex: the offers name zones that are being erased, so none may be shown, answered or followed again.
    static func replaceShared() {
        shared.retire()
        shared = PurgeOfferKeeper(defaults: .standard)
    }

    func retire() {
        retired = true
        for watcher in watchers.values { watcher.cancel() }
        watchers = [:]
        offers = []
    }

    /// The one offer the screen shows: an open question, then a deletion that did not go through, so saving
    /// another zone never hides it for good, then the newest result.
    var offer: PurgeOffer? {
        get {
            offers.last { $0.outcome == .offered } ?? offers.first { $0.outcome.needsAttention } ?? offers.last
        }
        set {
            if let newValue { self[newValue.id] = newValue } else if let shown = offer { self[shown.id] = nil }
        }
    }

    subscript(zone: UUID) -> PurgeOffer? {
        get { offers.first { $0.id == zone } }
        set {
            guard !retired else { return }
            let index = offers.firstIndex { $0.id == zone }
            switch (index, newValue) {
            case let (index?, value?): offers[index] = value
            case let (index?, nil): offers.remove(at: index)
            case let (nil, value?): offers.append(value)
            case (nil, nil): break
            }
        }
    }

    /// Asks about `offer`'s circle, in place of what was said about the same zone before.
    func ask(_ offer: PurgeOffer) {
        watch(offer.id, nil)
        self[offer.id] = offer
        markUnanswered(offer.id)
    }

    /// The offer was declined, or its result was read.
    func forget(_ zone: UUID) {
        watch(zone, nil)
        self[zone] = nil
        clearUnanswered(zone)
    }

    // MARK: Following a deletion

    func isWatched(_ zone: UUID) -> Bool { watchers[zone] != nil }

    /// Follows the deletion `ticket` of the zone's offer until it is settled, in place of an earlier one. It runs here
    /// and not in an editor, so it starts even when the editor that asked for the deletion is gone by now.
    func follow(_ ticket: DeletionID, for zone: UUID, through deletions: any DeletionCoordinator) {
        guard !retired else { return }
        watch(zone, Task {
            for await state in deletions.updates(for: ticket) {
                // Only the offer this deletion belongs to is its to change.
                guard !Task.isCancelled, self[zone]?.ticket == ticket else { return }
                switch state {
                case let .pending(phone): self[zone]?.outcome = .pending(phone: phone)
                case let .confirmed(phone, hub): self[zone]?.outcome = .confirmed(phone: phone, hub: hub)
                case let .quarantined(phone, code): self[zone]?.outcome = .quarantined(phone: phone, code: code)
                }
            }
            if !Task.isCancelled { watchers[zone] = nil }
        })
    }

    /// `watcher` takes over from the zone's earlier one; nil only stops it.
    private func watch(_ zone: UUID, _ watcher: Task<Void, Never>?) {
        watchers[zone]?.cancel()
        watchers[zone] = watcher
    }

    // MARK: Questions kept over a relaunch

    var unanswered: [UUID] {
        (defaults?.stringArray(forKey: Self.unansweredKey) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// False when the zone's question was kept already.
    @discardableResult
    func markUnanswered(_ zone: UUID) -> Bool {
        let kept = unanswered
        guard !retired, !kept.contains(zone) else { return false }
        defaults?.set((kept + [zone]).map(\.uuidString), forKey: Self.unansweredKey)
        return true
    }

    func clearUnanswered(_ zone: UUID) {
        let kept = unanswered
        guard !retired, kept.contains(zone) else { return }
        defaults?.set(kept.filter { $0 != zone }.map(\.uuidString), forKey: Self.unansweredKey)
    }
}
