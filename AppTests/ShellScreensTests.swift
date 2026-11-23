import CoreLocation
import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

private let hubFresh = HistoryFreshness(origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
private let savedCopy = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))

@Suite struct StatusHeadlineTests {
    @Test func stoppedTrackingComesBeforeEverythingElse() {
        let quiet = OutboxStatus()
        let stopped = StatusHeadline(quiet, history: hubFresh, stopped: .locationOff)
        #expect(stopped.title == "Tracking stopped" && stopped.tone == .error)
        let withTrouble = OutboxStatus(pendingPoints: 5, quarantinedPoints: 3)
        #expect(StatusHeadline(withTrouble, history: savedCopy, stopped: .whileUsing).title == "Tracking stopped")
        #expect(StatusHeadline(nil, history: nil, stopped: .preciseOff).tone == .error)
    }

    @Test func onlyAnEmptyQueueWithAHubAnswerIsGreen() {
        let quiet = OutboxStatus()
        #expect(StatusHeadline(quiet, history: hubFresh).title == "Everything is on the hub")
        #expect(StatusHeadline(quiet, history: hubFresh).tone == .ok)
        let unknown = StatusHeadline(quiet, history: nil)
        #expect(unknown.tone == .neutral && unknown.title == "Nothing waiting to upload")
    }

    @Test func heldBackPointsUsePlainWords() {
        let held = StatusHeadline(OutboxStatus(quarantinedPoints: 3), history: hubFresh)
        #expect(held.title == "3 points held back" && held.tone == .error)
        #expect(StatusHeadline(OutboxStatus(quarantinedOperations: 1), history: hubFresh).title == "An upload was held back")
        let note = SyncText.uploadNote(OutboxStatus(quarantinedPoints: 3)) ?? ""
        #expect(!note.contains("Diagnostics") && !note.localizedCaseInsensitiveContains("quarantine"))
        #expect(note.contains("Send again"))
        #expect(note.hasSuffix("Held back deletions are not sent again."))
    }

    @Test func theSendAgainActionShowsOnlyWhileSomethingIsHeldBackAndNamesTheHubReason() {
        let held = OutboxStatus(quarantinedOperations: 2, quarantinedPoints: 3, quarantineReasons: ["invalid_body", "payload_too_large"])
        #expect(SyncText.hasHeldBack(held) && !SyncText.hasHeldBack(OutboxStatus()) && !SyncText.hasHeldBack(nil))
        #expect(SyncText.heldBackReason(held) == "invalid_body, payload_too_large")
        #expect(SyncText.heldBackReason(OutboxStatus(quarantinedOperations: 1)) == nil)
        #expect(SyncText.sendAgainLabel(held) == "Send 3 points held back again")
        #expect(SyncText.sendAgainLabel(OutboxStatus(quarantinedOperations: 1)) == "Send held back uploads again")
    }

    @Test func theQueueCountsItemsNotOperations() {
        #expect(SyncText.queue(OutboxStatus(queuedOperations: 1)) == "1 item, 0 points")
        #expect(SyncText.queue(OutboxStatus(queuedOperations: 3)) == "3 items, 0 points")
        #expect(SyncText.queue(OutboxStatus()) == "0 items, 0 points")
        #expect(SettingsText.queue(OutboxStatus(pendingPoints: 40, queuedOperations: 2)) == "2 items, 40 points")
    }
}

@Suite struct ShellWordingTests {
    @Test func theLocationNoteNamesTheCause() {
        let always = LocationSetting(authorisation: .authorizedAlways, accuracy: .fullAccuracy)
        #expect(LocationNote.text(for: always) == nil)
        let whileUsing = LocationNote.text(for: LocationSetting(authorisation: .authorizedWhenInUse, accuracy: .fullAccuracy))
        #expect(whileUsing?.hasPrefix("Location is set to While Using.") == true)
        let off = LocationNote.text(for: LocationSetting(authorisation: .denied, accuracy: .fullAccuracy))
        #expect(off?.hasPrefix("Location is off.") == true)
        let imprecise = LocationNote.text(for: LocationSetting(authorisation: .authorizedAlways, accuracy: .reducedAccuracy))
        #expect(imprecise?.hasPrefix("Precise location is off.") == true)
        #expect(LocationNote.text(for: LocationSetting(authorisation: .notDetermined, accuracy: .fullAccuracy)) == nil)
    }

    @Test func pairingFailuresReadInPlainWords() {
        let used = HubError.rejected(status: 401, code: "invitation_invalid", message: "bad code")
        #expect(PairingMessage.text(for: used).hasPrefix("This invitation was already used or has expired."))
        #expect(PairingMessage.text(for: HubError.server(status: 500, code: nil)) == "The hub answered unexpectedly. Try again.")
        #expect(PairingMessage.text(for: HubError.malformedReply) == "The hub answered unexpectedly. Try again.")
        #expect(PairingMessage.text(for: HubError.unreachable).contains("cannot be reached"))
        struct Odd: Error {}
        for error in [used, .pinMismatch, .rejected(status: 400, code: "x", message: "y"), .unreachable] as [HubError] {
            #expect(!PairingMessage.text(for: error).contains("HubError") && !PairingMessage.text(for: error).contains("("))
        }
        #expect(PairingMessage.text(for: Odd()) == "Pairing did not work. Try again.")
    }

    @Test func aLostPairingSaysWhy() {
        #expect(PairingLoss.expiredOrRevoked.cardText == "Your pairing expired or was revoked. Pair again.")
        #expect(PairingLoss.notPaired.pairingLine == nil)
        #expect(PairingLoss.certificateChanged.pairingLine?.contains("certificate") == true)
        #expect(SettingsText.pairing(.unpaired, loss: .expiredOrRevoked) == "Expired or removed on the hub")
        #expect(SettingsText.pairing(.unpaired, loss: .notPaired) == "Not paired")
    }

    @Test func theRemovalResultHidesTheHubCode() {
        let circle = ZoneCircle(centre: Coordinate(latitude: 1, longitude: 1), radiusMetres: 100)
        var offer = PurgeOffer(id: UUID(), zoneName: "Zone 1", circle: circle, outcome: .quarantined(phone: 4, code: "bad_area"))
        #expect(!offer.summary.contains("bad_area") && offer.summary.hasPrefix("Removed 4 here."))
        offer.outcome = .offered
        #expect(offer.summary.contains("cannot be undone") && offer.summary.contains("your hub"))
        offer.outcome = .pending(phone: 4)
        #expect(offer.summary == "Removed 4 here. Waiting for the hub.")
    }
}

private final class FakeZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Zone]
    private(set) var removed: [UUID] = []

    init(_ zones: [Zone] = []) { stored = zones }

    func zones() async throws -> [Zone] { lock.withLock { stored } }
    func save(_ zone: Zone) async throws {
        lock.withLock {
            stored.removeAll { $0.id == zone.id }
            stored.append(zone)
        }
    }
    func remove(id: UUID) async throws { lock.withLock { removed.append(id) } }
    func updates() -> AsyncStream<[Zone]> { AsyncStream { $0.finish() } }
}

/// A zone store whose save waits until the test releases it, and says when a save has started.
private final class HeldZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Zone]
    private var held: CheckedContinuation<Void, Never>?
    private var released = false
    let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation

    init(_ zones: [Zone] = []) {
        stored = zones
        (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
    }

    func zones() async throws -> [Zone] { lock.withLock { stored } }
    func save(_ zone: Zone) async throws {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if released { return true }
                held = continuation
                return false
            }
            enteredContinuation.yield()
            if resumeNow { continuation.resume() }
        }
        lock.withLock {
            stored.removeAll { $0.id == zone.id }
            stored.append(zone)
        }
    }
    func release() {
        let continuation = lock.withLock {
            released = true
            defer { held = nil }
            return held
        }
        continuation?.resume()
    }
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> { AsyncStream { $0.finish() } }
}

private struct NoDeletions: DeletionCoordinator {
    func delete(_ target: DeletionTarget) async throws -> DeletionTicket { throw HubError.notPaired }
    func state(of id: DeletionID) async throws -> DeletionState { throw HubError.notPaired }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { AsyncStream { $0.finish() } }
    func pending() async throws -> [DeletionTicket] { [] }
}

@Suite @MainActor struct ZoneEditorModelTests {
    private let here = Coordinate(latitude: 10, longitude: 20)

    @Test func aBlankNameFallsBackToTheDefaultName() async throws {
        let store = FakeZones()
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginNew(at: here)
        model.draft?.name = "   "
        await model.saveDraft()
        let saved = try await store.zones()
        #expect(saved.map(\.name) == ["Zone 1"] && model.draft == nil)
    }

    @Test func aLongPressDoesNotReplaceAZoneBeingEdited() {
        let zone = Zone(
            id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let model = ZoneEditorModel(store: FakeZones([zone]), deletions: NoDeletions())
        model.beginEdit(zone)
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        #expect(model.draft == zone)
        model.cancelDraft()
        model.beginNew(at: here)
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        #expect(model.draft?.circle.centre == Coordinate(latitude: 11, longitude: 21))
    }

    @Test func aLateSaveLeavesANewerDraftAloneAndOffersNoPurgeForAnExistingZone() async throws {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let store = HeldZones([zone])
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginEdit(zone)
        let save = Task { await model.saveDraft() }
        _ = await store.entered.first { _ in true }
        model.cancelDraft()
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        let newer = model.draft
        store.release()
        await save.value
        #expect(model.draft == newer && newer != nil)
        #expect(model.offer == nil)
    }

    @Test func aLateSaveOfANewZoneStillOffersItsPurge() async throws {
        let store = HeldZones()
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginNew(at: here)
        let saved = try #require(model.draft)
        let save = Task { await model.saveDraft() }
        _ = await store.entered.first { _ in true }
        model.cancelDraft()
        let existing = Zone(id: UUID(), name: "Work", circle: ZoneCircle(centre: here, radiusMetres: 300))
        model.beginEdit(existing)
        store.release()
        await save.value
        #expect(model.draft == existing)
        #expect(model.offer?.id == saved.id && model.offer?.outcome == .offered)
    }

    @Test func aZoneIsRemovedOnlyAfterConfirming() async {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let store = FakeZones([zone])
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.askDelete(zone)
        #expect(model.pendingDelete == zone && store.removed.isEmpty)
        model.cancelDelete()
        await model.confirmDelete()
        #expect(store.removed.isEmpty)
        model.askDelete(zone)
        await model.confirmDelete()
        #expect(store.removed == [zone.id] && model.pendingDelete == nil)
    }
}
