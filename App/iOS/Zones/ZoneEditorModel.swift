import Foundation
import Observation
import TrackexCore
import TrackexStore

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
    static let limitMessage = "You have \(ZoneLimitReached.maximum) zones, the most Trackex can keep. Delete one to add another."

    private(set) var zones: [Zone] = []
    var selection: UUID?
    var draft: Zone?
    private(set) var isNewDraft = false
    /// The purge offer to show, held by the keeper so it survives leaving the screen.
    var offer: PurgeOffer? { keeper.offer }
    /// The offer that still waits for an answer, which the screen asks about.
    var openQuestion: PurgeOffer? { offer?.outcome == .offered ? offer : nil }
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
    /// The circle the open draft's zone was last saved with; nil for a new draft.
    @ObservationIgnored private var savedCircle: ZoneCircle?

    private let store: any ZoneStoring
    private let deletions: any DeletionCoordinator
    @ObservationIgnored private var watcher: Task<Void, Never>?
    private let keeper: PurgeOfferKeeper

    init(store: any ZoneStoring, deletions: any DeletionCoordinator, keeper: PurgeOfferKeeper = PurgeOfferKeeper()) {
        self.store = store
        self.deletions = deletions
        self.keeper = keeper
    }

    func start() {
        // Back on the screen with a purge the hub has not settled: follow it again.
        for offer in keeper.offers where !keeper.isWatched(offer.id) {
            if let ticket = offer.ticket, case .pending = offer.outcome {
                keeper.follow(ticket, for: offer.id, through: deletions)
            }
        }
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

    /// The app ended before a purge offer was answered: ask it again for the zone as it is saved now. One question
    /// at a time; another one still kept waits for the next visit.
    func askUnanswered() async {
        let waiting = keeper.unanswered.filter { keeper[$0] == nil }
        guard !waiting.isEmpty, let saved = try? await store.zones() else { return }
        for id in waiting where keeper[id] == nil {
            guard let zone = saved.first(where: { $0.id == id }) else {
                // Deleted meanwhile, or never saved: nothing hides those points.
                keeper.clearUnanswered(id)
                continue
            }
            guard offer?.outcome != .offered else { return }
            keeper.ask(PurgeOffer(id: id, zoneName: zone.name, circle: zone.circle, outcome: .offered))
        }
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
            guard zones.count < ZoneLimitReached.maximum else {
                notice = Self.limitMessage
                return
            }
            let circle = ZoneCircle(centre: coordinate, radiusMetres: Self.defaultRadiusMetres)
            draft = Zone(id: UUID(), name: Self.defaultName(existing: zones), circle: circle)
            draftGeneration += 1
            isNewDraft = true
            savedCircle = nil
            selection = nil
            notice = nil
            errorMessage = nil
            saveFailed = false
        }
    }

    func beginEdit(_ zone: Zone) {
        notice = nil
        errorMessage = nil
        saveFailed = false
        draft = zone
        savedCircle = zone.circle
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
        errorMessage = nil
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
        // Points already inside ground the zone did not cover before are hidden from now on, not deleted, so the
        // owner is asked about them. The question is kept before the save: the app may end right after it.
        let offers = Self.addsGround(zone.circle, to: isNewDraft ? nil : savedCircle)
        let marked = offers && keeper.markUnanswered(zone.id)
        do {
            try await store.save(zone)
        } catch {
            if marked { keeper.clearUnanswered(zone.id) }
            // Trying again cannot help here, so this message stands instead of the failed save's.
            if error is ZoneLimitReached {
                errorMessage = Self.limitMessage
                return
            }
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
                savedCircle = zone.circle
                selection = zone.id
            }
        }
        if offers {
            keeper.ask(PurgeOffer(id: zone.id, zoneName: zone.name, circle: zone.circle, outcome: .offered))
        }
    }

    /// Whether `circle` covers a place `saved` did not; always for a zone not saved before.
    static func addsGround(_ circle: ZoneCircle, to saved: ZoneCircle?) -> Bool {
        guard let saved else { return true }
        return circle.centre != saved.centre || circle.radiusMetres > saved.radiusMetres
    }

    /// Asks first: deleting a zone shows the points that were kept inside it on the map again.
    func askDelete(_ zone: Zone) { pendingDelete = zone }

    func cancelDelete() { pendingDelete = nil }

    func delete(_ zone: Zone) async {
        notice = nil
        errorMessage = nil
        do {
            try await store.remove(id: zone.id)
            if draft?.id == zone.id { cancelDraft() }
            // Without the zone nothing hides its points, so there is nothing left to ask or to say about them. A
            // deletion under way is still reported.
            switch keeper[zone.id]?.outcome {
            case .offered, .failed: keeper.forget(zone.id)
            default: keeper.clearUnanswered(zone.id)
            }
        } catch {
            errorMessage = "The zone was not removed."
        }
    }

    /// Accepting `shown`, the offer the question on screen was about: delete its area on the phone at once, then follow
    /// the hub. When that offer was answered, replaced or erased meanwhile, nothing is deleted: a larger circle than
    /// the owner saw needs an answer of its own.
    func acceptPurge(_ shown: PurgeOffer) {
        guard shown.outcome == .offered, keeper[shown.id] == shown else { return }
        var asked = shown
        asked.outcome = .removing
        keeper[asked.id] = asked
        let deletions = deletions
        let keeper = keeper
        // Bound to the keeper, not this editor: the answer lands and is followed even if the screen was left meanwhile.
        // It lands only on the offer it was given for: the same zone may have been enlarged and asked about again.
        Task { [asked] in
            guard keeper[asked.id] == asked else { return }
            do {
                let ticket = try await deletions.delete(.area(asked.circle))
                guard keeper[asked.id] == asked else { return }
                // The store holds the deletion now, so a relaunch carries it out without asking again.
                keeper.clearUnanswered(asked.id)
                keeper[asked.id]?.ticket = ticket.id
                keeper[asked.id]?.outcome = .pending(phone: ticket.localDeleted)
                keeper.follow(ticket.id, for: asked.id, through: deletions)
            } catch {
                guard keeper[asked.id] == asked else { return }
                keeper[asked.id]?.outcome = .failed
            }
        }
    }

    /// Declining `shown` keeps the points; the map still hides them (M05). An offer that has changed since stays.
    func declinePurge(_ shown: PurgeOffer) {
        if keeper[shown.id] == shown { keeper.forget(shown.id) }
    }

    /// Done under a result: puts it away, also when the same deletion was confirmed since the line was drawn. A question
    /// or a refusal that took its place has not been read, so it stays.
    func dismissResult(_ shown: PurgeOffer) {
        guard let held = keeper[shown.id] else { return }
        let confirmedSince = held.ticket != nil && held.ticket == shown.ticket && !held.outcome.needsAttention
        if held == shown || confirmedSince { keeper.forget(shown.id) }
    }
}
