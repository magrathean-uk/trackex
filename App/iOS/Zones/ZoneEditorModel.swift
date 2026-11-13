import Foundation
import Observation
import TrackexCore

/// The purge offer shown after a new zone is saved, and what became of it.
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
    }

    let id: UUID
    var zoneName: String
    var circle: ZoneCircle
    var outcome: Outcome

    var summary: String {
        switch outcome {
        case .offered: return "Remove the points already inside \(zoneName)?"
        case .removing: return "Removing the points..."
        case let .pending(phone): return "Phone: \(phone) removed. Hub: pending"
        case let .confirmed(phone, hub): return "Phone: \(phone) removed. Hub: \(hub) removed"
        case let .quarantined(phone, code): return "Phone: \(phone) removed. Hub refused it (\(code))"
        case .failed: return "Could not remove the points. They are kept."
        }
    }
}

@MainActor
@Observable
final class ZoneEditorModel {
    static let defaultRadiusMetres: Double = 150
    static let radiusRange = Contract.circleRadiusRange

    private(set) var zones: [Zone] = []
    var selection: UUID?
    var draft: Zone?
    private(set) var isNewDraft = false
    var offer: PurgeOffer?
    var errorMessage: String?

    private let store: any ZoneStoring
    private let deletions: any DeletionCoordinator
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var purgeWatcher: Task<Void, Never>?

    init(store: any ZoneStoring, deletions: any DeletionCoordinator) {
        self.store = store
        self.deletions = deletions
    }

    func start() {
        guard watcher == nil else { return }
        let store = store
        watcher = Task { [weak self] in
            for await list in store.updates() { self?.zones = list }
        }
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
    }

    static func clamp(_ radius: Double) -> Double {
        min(max(radius, radiusRange.lowerBound), radiusRange.upperBound)
    }

    static func defaultName(existing: [Zone]) -> String {
        let names = Set(existing.map(\.name))
        var n = existing.count + 1
        while names.contains("Zone \(n)") { n += 1 }
        return "Zone \(n)"
    }

    /// A long press on the map starts a new zone with the default radius.
    func beginNew(at coordinate: Coordinate) {
        let circle = ZoneCircle(centre: coordinate, radiusMetres: Self.defaultRadiusMetres)
        draft = Zone(id: UUID(), name: Self.defaultName(existing: zones), circle: circle)
        isNewDraft = true
        selection = nil
    }

    func beginEdit(_ zone: Zone) {
        draft = zone
        isNewDraft = false
        selection = zone.id
    }

    func setRadius(_ radius: Double) {
        draft?.circle.radiusMetres = Self.clamp(radius)
    }

    func cancelDraft() {
        draft = nil
        selection = nil
    }

    func saveDraft() async {
        guard var zone = draft else { return }
        zone.circle.radiusMetres = Self.clamp(zone.circle.radiusMetres)
        let name = zone.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { zone.name = name }
        do {
            try await store.save(zone)
        } catch {
            errorMessage = "The zone was not saved."
            return
        }
        let wasNew = isNewDraft
        draft = nil
        selection = nil
        errorMessage = nil
        if wasNew {
            offer = PurgeOffer(id: zone.id, zoneName: zone.name, circle: zone.circle, outcome: .offered)
        }
    }

    func delete(_ zone: Zone) async {
        do {
            try await store.remove(id: zone.id)
            if draft?.id == zone.id { cancelDraft() }
        } catch {
            errorMessage = "The zone was not removed."
        }
    }

    /// Accepting the offer: delete the area on the phone at once, then follow the hub.
    func acceptPurge() {
        guard let current = offer, current.outcome == .offered else { return }
        offer?.outcome = .removing
        let deletions = deletions
        Task { [weak self] in
            do {
                let ticket = try await deletions.delete(.area(current.circle))
                guard let self, self.offer?.id == current.id else { return }
                self.offer?.outcome = .pending(phone: ticket.localDeleted)
                self.follow(ticket.id)
            } catch {
                guard let self, self.offer?.id == current.id else { return }
                self.offer?.outcome = .failed
            }
        }
    }

    /// Declining keeps the points; the map still hides them (M05).
    func declinePurge() {
        purgeWatcher?.cancel()
        offer = nil
    }

    private func follow(_ id: DeletionID) {
        purgeWatcher?.cancel()
        let deletions = deletions
        purgeWatcher = Task { [weak self] in
            for await state in deletions.updates(for: id) {
                guard let self, self.offer != nil else { return }
                switch state {
                case let .pending(phone): self.offer?.outcome = .pending(phone: phone)
                case let .confirmed(phone, hub): self.offer?.outcome = .confirmed(phone: phone, hub: hub)
                case let .quarantined(phone, code): self.offer?.outcome = .quarantined(phone: phone, code: code)
                }
            }
        }
    }
}
