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
    /// The deletion this offer started, so a pending result can be followed again on return to the screen.
    var ticket: DeletionID?

    var summary: String {
        switch outcome {
        case .offered:
            return "Delete the points already inside \(zoneName)? Deleting removes them from this phone and from your hub, "
                + "and this cannot be undone. If you keep them, they stay on this phone, hidden while the zone exists."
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

/// The purge offer and its result, kept apart from the editor so they outlive it: leaving Zones and returning
/// shows a pending or refused purge again instead of forgetting it. One per app (`shared`); a test makes its own.
@MainActor
@Observable
final class PurgeOfferKeeper {
    static let shared = PurgeOfferKeeper()

    var offer: PurgeOffer?
    @ObservationIgnored var watcher: Task<Void, Never>?
}

@MainActor
@Observable
final class ZoneEditorModel {
    static let defaultRadiusMetres: Double = 150
    /// The editor starts at 25 m (A12): a smaller circle is under phone GPS accuracy and would let points
    /// through its edge. Zones saved earlier at 10 to 20 m stay valid (`Contract.circleRadiusRange`).
    static let radiusRange: ClosedRange<Double> = 25...Contract.circleRadiusRange.upperBound
    /// Slider step: 5 m keeps 25 m on the grid.
    static let radiusStep: Double = 5
    static let polarMessage = "A zone cannot be centred beyond 84 degrees latitude, near where the map ends."

    private(set) var zones: [Zone] = []
    var selection: UUID?
    var draft: Zone?
    private(set) var isNewDraft = false
    /// The purge offer, held by the keeper so it survives leaving the screen.
    var offer: PurgeOffer? {
        get { keeper.offer }
        set { keeper.offer = newValue }
    }
    var errorMessage: String?
    /// Why a request to place a zone did nothing (a saved zone is open, or a first save is pending).
    var notice: String?
    /// The last save failed and its draft is kept as edited.
    private(set) var saveFailed = false
    var saveStatus: ZoneSaveStatus { isSaving ? .saving : (saveFailed ? .failed : .idle) }
    /// True while a save is in flight: Save is disabled, so saves of one draft never overlap (N22 fix 3).
    private(set) var isSaving = false
    /// A new zone's first save is in flight: its name, radius and place cannot change, so the purge offer that
    /// follows always uses the circle the owner sees (#160).
    var editsLocked: Bool { isSaving && isNewDraft }
    /// The zone G asked to delete, until he confirms or cancels.
    var pendingDelete: Zone?
    /// Changes whenever a draft is opened, replaced or closed; a save applies its result to the draft only
    /// while this still matches the value it started with.
    @ObservationIgnored private var draftGeneration = 0

    private let store: any ZoneStoring
    private let deletions: any DeletionCoordinator
    @ObservationIgnored private var watcher: Task<Void, Never>?
    private let keeper: PurgeOfferKeeper
    private var purgeWatcher: Task<Void, Never>? {
        get { keeper.watcher }
        set { keeper.watcher = newValue }
    }

    init(store: any ZoneStoring, deletions: any DeletionCoordinator, keeper: PurgeOfferKeeper = PurgeOfferKeeper()) {
        self.store = store
        self.deletions = deletions
        self.keeper = keeper
    }

    func start() {
        // Back on the screen with a purge the hub has not settled: follow it again.
        if purgeWatcher == nil, let offer, let ticket = offer.ticket, case .pending = offer.outcome { follow(ticket) }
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

    /// A long press on the map, or "Add Zone Here", starts a new zone with the default radius. On a new, unsaved
    /// draft it moves only the centre, so a typed name and a chosen radius survive. While a saved zone is being
    /// edited, or a first save is pending, it does nothing and says why (`ZoneDraftPlacement`).
    func beginNew(at coordinate: Coordinate) {
        switch ZoneDraftPlacement.decide(hasDraft: draft != nil, isNewDraft: isNewDraft, firstSavePending: editsLocked) {
        case let .refuse(reason):
            notice = reason.message
        case .moveCentre:
            draft?.circle.centre = coordinate
            notice = nil
        case .openNew:
            let circle = ZoneCircle(centre: coordinate, radiusMetres: Self.defaultRadiusMetres)
            draft = Zone(id: UUID(), name: Self.defaultName(existing: zones), circle: circle)
            draftGeneration += 1
            isNewDraft = true
            selection = nil
            notice = nil
            saveFailed = false
        }
    }

    func beginEdit(_ zone: Zone) {
        notice = nil
        saveFailed = false
        draft = zone
        draftGeneration += 1
        isNewDraft = false
        selection = zone.id
    }

    func setRadius(_ radius: Double) {
        guard !editsLocked else { return }
        draft?.circle.radiusMetres = Self.clamp(radius)
    }

    func setName(_ name: String) {
        guard !editsLocked else { return }
        draft?.name = name
    }

    func cancelDraft() {
        notice = nil
        saveFailed = false
        draftGeneration += 1
        draft = nil
        selection = nil
    }

    func saveDraft() async {
        guard !isSaving, let started = draft else { return }
        var zone = started
        saveFailed = false
        isSaving = true
        defer { isSaving = false }
        // The 25 m floor is for new zones and explicit resizes (`setRadius` clamps); an existing zone saved
        // earlier at 10 to 24 m keeps its radius through a rename, or its added ring would lose points (APP-05).
        if isNewDraft { zone.circle.radiusMetres = Self.clamp(zone.circle.radiusMetres) }
        let name = zone.name.trimmingCharacters(in: .whitespacesAndNewlines)
        zone.name = name.isEmpty ? Self.defaultName(existing: zones.filter { $0.id != zone.id }) : name
        guard zone.circle.staysWithinMapLatitudes else {
            errorMessage = Self.polarMessage
            return
        }
        // Bound to this draft before the await: the owner may cancel and open another draft while the
        // write is in flight; the result must not clear that draft or borrow its isNewDraft. A failure is
        // still reported, since it belongs to the save, not to the draft on screen.
        let generation = draftGeneration
        let wasNew = isNewDraft
        do {
            try await store.save(zone)
        } catch {
            // The draft stays exactly as edited, beside the message, for another try.
            errorMessage = "The zone was not saved."
            if draftGeneration == generation { saveFailed = true }
            return
        }
        if draftGeneration == generation {
            errorMessage = nil
            if draft == started {
                draft = nil
                selection = nil
            } else {
                // An existing zone edited while the write ran (only a new zone's first save locks edits): the
                // zone is saved as it was when Save was tapped, and the newer draft stays open for a second save.
                isNewDraft = false
                selection = zone.id
            }
        }
        if wasNew {
            // The previous zone's purge watcher must not write onto this zone's offer.
            purgeWatcher?.cancel()
            purgeWatcher = nil
            offer = PurgeOffer(id: zone.id, zoneName: zone.name, circle: zone.circle, outcome: .offered)
        }
    }

    /// Asks first: deleting a zone shows the points that were kept inside it on the map again.
    func askDelete(_ zone: Zone) { pendingDelete = zone }

    func cancelDelete() { pendingDelete = nil }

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
        let keeper = keeper
        // Bound to the keeper, not this editor: the answer lands even if the screen was left meanwhile.
        Task { [weak self] in
            do {
                let ticket = try await deletions.delete(.area(current.circle))
                guard keeper.offer?.id == current.id else { return }
                keeper.offer?.ticket = ticket.id
                keeper.offer?.outcome = .pending(phone: ticket.localDeleted)
                self?.follow(ticket.id)
            } catch {
                guard keeper.offer?.id == current.id else { return }
                keeper.offer?.outcome = .failed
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
        // The offer this watcher belongs to: a different offer on screen later is not its to change.
        let offerID = offer?.id
        let keeper = keeper
        purgeWatcher = Task {
            for await state in deletions.updates(for: id) {
                guard !Task.isCancelled, let offerID, keeper.offer?.id == offerID else { return }
                switch state {
                case let .pending(phone): keeper.offer?.outcome = .pending(phone: phone)
                case let .confirmed(phone, hub): keeper.offer?.outcome = .confirmed(phone: phone, hub: hub)
                case let .quarantined(phone, code): keeper.offer?.outcome = .quarantined(phone: phone, code: code)
                }
            }
            if !Task.isCancelled { keeper.watcher = nil }
        }
    }
}
