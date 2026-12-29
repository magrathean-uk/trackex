import CoreLocation
import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// The hub's complete answer: without a confirmed time the headline still says "Checking history".
private let hubFresh = HistoryFreshness(
    origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), lastConfirmedAt: Date(timeIntervalSince1970: 1_800_000_000))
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
        #expect(StatusHeadline(quiet, history: hubFresh).title == "Up to date")
        #expect(StatusHeadline(quiet, history: hubFresh).tone == .ok)
        let unknown = StatusHeadline(quiet, history: nil)
        #expect(unknown.tone == .neutral && unknown.title == "Nothing waiting to upload")
        // A hub reading with no confirmed time is still being checked, so it is not green either.
        let unconfirmed = StatusHeadline(quiet, history: HistoryFreshness(origin: .hub, fetchedAt: .now))
        #expect(unconfirmed.tone == .neutral && unconfirmed.title == "Checking history")
    }

    @Test func heldBackPointsUsePlainWords() {
        let held = StatusHeadline(OutboxStatus(quarantinedPoints: 3), history: hubFresh)
        #expect(held.title == "3 points not sent" && held.tone == .error)
        #expect(StatusHeadline(OutboxStatus(quarantinedOperations: 1), history: hubFresh).title == "An upload was not sent")
        let note = SyncText.uploadNote(OutboxStatus(quarantinedPoints: 3)) ?? ""
        #expect(!note.contains("Diagnostics") && !note.localizedCaseInsensitiveContains("quarantine"))
        #expect(note.contains("stay on this phone") && !note.contains("Send Again"), "the button names itself")
        #expect(note.hasSuffix("Refused day and area deletions are not sent again."))
    }

    @Test func theSendAgainActionShowsOnlyWhileSomethingIsHeldBackAndNamesTheHubReason() {
        let held = OutboxStatus(quarantinedOperations: 2, quarantinedPoints: 3, quarantineReasons: ["invalid_body", "payload_too_large"])
        #expect(SyncText.hasHeldBack(held) && !SyncText.hasHeldBack(OutboxStatus()) && !SyncText.hasHeldBack(nil))
        #expect(SyncText.heldBackReason(held) == "invalid_body, payload_too_large")
        #expect(SyncText.heldBackReason(OutboxStatus(quarantinedOperations: 1)) == nil)
        #expect(SyncText.sendAgainLabel(held) == "Send 3 points again")
        #expect(SyncText.sendAgainLabel(OutboxStatus(quarantinedOperations: 1)) == "Send the unsent uploads again")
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
        #expect(PairingLoss.expiredOrRevoked.cardText == "Your pairing expired or was revoked.")
        // The card's button and the sheet's own line carry the action; the loss lines only say what happened.
        for loss in [PairingLoss.expiredOrRevoked, .certificateChanged] {
            #expect(!loss.cardText.contains("Pair again") && loss.pairingLine?.contains("invitation") == false)
        }
        #expect(PairingLoss.notPaired.pairingLine == nil)
        #expect(PairingLoss.certificateChanged.pairingLine?.contains("certificate") == true)
        #expect(SettingsText.pairing(.unpaired, loss: .expiredOrRevoked) == "Expired or removed on the hub")
        #expect(SettingsText.pairing(.unpaired, loss: .notPaired) == "Not paired")
    }

    @Test func theRemovalResultHidesTheHubCode() {
        let circle = ZoneCircle(centre: Coordinate(latitude: 1, longitude: 1), radiusMetres: 100)
        var offer = PurgeOffer(id: UUID(), zoneName: "Zone 1", circle: circle, outcome: .quarantined(phone: 4, code: "bad_area"))
        #expect(!offer.summary.contains("bad_area") && offer.summary.hasPrefix("Deleted 4 here."))
        offer.outcome = .offered
        #expect(offer.summary.contains("cannot be undone") && offer.summary.contains("your hub"))
        offer.outcome = .pending(phone: 4)
        #expect(offer.summary.hasPrefix("Deleted 4 here.") && offer.summary.contains("keep Trackex installed"))
    }
}

final class FakeZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Zone]
    private(set) var removed: [UUID] = []
    /// While true a save throws, as a failed write does.
    var failSaves = false

    init(_ zones: [Zone] = []) { stored = zones }

    func zones() async throws -> [Zone] { lock.withLock { stored } }
    func save(_ zone: Zone) async throws {
        if failSaves { throw HubError.unreachable }
        lock.withLock {
            stored.removeAll { $0.id == zone.id }
            stored.append(zone)
        }
    }
    func remove(id: UUID) async throws { lock.withLock { removed.append(id) } }
    func updates() -> AsyncStream<[Zone]> { AsyncStream { $0.finish() } }
}

/// A zone store whose save waits until the test releases it, and records that a save has started.
private final class HeldZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Zone]
    private var held: CheckedContinuation<Void, Never>?
    private var released = false
    private var entered = false
    var hasEntered: Bool { lock.withLock { entered } }

    init(_ zones: [Zone] = []) { stored = zones }

    func zones() async throws -> [Zone] { lock.withLock { stored } }
    func save(_ zone: Zone) async throws {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                entered = true
                if released { return true }
                held = continuation
                return false
            }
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

struct NoDeletions: DeletionCoordinator {
    func delete(_ target: DeletionTarget) async throws -> DeletionTicket { throw HubError.notPaired }
    func state(of id: DeletionID) async throws -> DeletionState { throw HubError.notPaired }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { AsyncStream { $0.finish() } }
    func pending() async throws -> [DeletionTicket] { [] }
}

@Suite @MainActor struct ZoneEditorModelTests {
    private let here = Coordinate(latitude: 10, longitude: 20)

    /// Starts a save and returns once the store holds it. Fails as soon as the save returns without reaching the
    /// store, or after a deadline if it does neither.
    private func startSave(_ model: ZoneEditorModel, into store: HeldZones) async throws -> Task<Void, Never> {
        let returned = Locked(false)
        let save = Task {
            await model.saveDraft()
            returned.mutate { $0 = true }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !store.hasEntered, !returned.value, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        if !store.hasEntered { store.release() }
        try #require(store.hasEntered, "the save did not reach the store")
        return save
    }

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
        defer { store.release() }
        let save = try await startSave(model, into: store)
        model.cancelDraft()
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        let newer = model.draft
        store.release()
        await save.value
        #expect(model.draft == newer && newer != nil)
        #expect(model.offer == nil)
    }

    /// #160: a radius or name change made while the store write is pending is not discarded: the draft stays
    /// open with it, and the second save stores it.
    /// #160, review rv-r3 blocker 2: while a new zone's first save is pending its name, radius and place cannot
    /// change, so the purge offer uses exactly the circle on screen.
    @Test func aNewZonesFirstSaveLocksItsEditsSoThePurgeUsesTheCircleShown() async throws {
        let store = HeldZones()
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginNew(at: here)
        let shown = try #require(model.draft)
        defer { store.release() }
        let save = try await startSave(model, into: store)
        #expect(model.editsLocked)
        model.setRadius(400)
        model.setName("Garden")
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        #expect(model.draft == shown, "nothing changed while the first save is pending")
        store.release()
        await save.value
        #expect(!model.editsLocked && model.draft == nil)
        #expect(model.offer?.circle == shown.circle)
        #expect(try await store.zones().first?.circle == shown.circle)
    }

    /// An existing zone edited while its save is pending keeps the newer edit open for a second save.
    @Test func anEditOfAnExistingZoneDuringASaveStaysOpenForASecondSave() async throws {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let store = HeldZones([zone])
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginEdit(zone)
        defer { store.release() }
        let save = try await startSave(model, into: store)
        #expect(!model.editsLocked)
        model.setRadius(400)
        store.release()
        await save.value
        #expect(model.draft?.circle.radiusMetres == 400)
        #expect(model.offer == nil)
        await model.saveDraft()
        #expect(try await store.zones().first?.circle.radiusMetres == 400)
        #expect(model.draft == nil)
    }

    @Test func aLateSaveOfANewZoneStillOffersItsPurge() async throws {
        let store = HeldZones()
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginNew(at: here)
        let saved = try #require(model.draft)
        defer { store.release() }
        let save = try await startSave(model, into: store)
        model.cancelDraft()
        let existing = Zone(id: UUID(), name: "Work", circle: ZoneCircle(centre: here, radiusMetres: 300))
        model.beginEdit(existing)
        store.release()
        await save.value
        #expect(model.draft == existing)
        #expect(model.offer?.id == saved.id && model.offer?.outcome == .offered)
    }

    /// The production path (#64): the dialog is shown for `pendingDelete`; Cancel and a dismissal clear it through
    /// `cancelDelete`, and Delete Zone hands the zone the dialog was shown for to `delete(_:)`, after the dismissal
    /// has already cleared `pendingDelete`.
    @Test func aZoneIsRemovedOnlyAfterConfirming() async throws {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let store = FakeZones([zone])
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.askDelete(zone)
        #expect(model.pendingDelete == zone && store.removed.isEmpty)
        model.cancelDelete()
        #expect(model.pendingDelete == nil && store.removed.isEmpty, "Cancel removes nothing")
        model.askDelete(zone)
        let shown = try #require(model.pendingDelete)
        model.cancelDelete()
        await model.delete(shown)
        #expect(store.removed == [zone.id] && model.pendingDelete == nil)
    }
}

/// Item 4: no Units setting. Days, Day figures and the speed key all follow the region through `DayFormat`;
/// a UK or US region reads miles and mph, a metric one kilometres (or metres under 1 km) and km/h.
@Suite struct DistanceUnitsFollowTests {
    private let metric = Locale(identifier: "de_DE")
    private let us = Locale(identifier: "en_US")
    private let uk = Locale(identifier: "en_GB")

    @Test func daysUseTheRegionsUnits() {
        #expect(DaysText.distance(16_093.44, locale: uk) == "10.0 mi")
        #expect(DaysText.speed(10, locale: uk) == "22 mph")
        #expect(DaysText.spokenSpeed(10, locale: uk) == "22 miles per hour")
        #expect(DaysText.distance(12_345, locale: metric) == "12,3 km", "decimal separator follows the region")
        #expect(DaysText.speed(10, locale: metric) == "36 km/h")
        #expect(DaysText.spokenDistance(12_345, locale: metric) == "12,3 kilometres")
        #expect(DaysText.distance(850, locale: metric) == "850 m")
        #expect(DaysText.distance(50, locale: us) == "164 ft")
    }

    @Test func daysAndDayDetailsAgree() {
        for locale in [metric, us, uk, Locale(identifier: "fr_FR")] {
            for metres in [0.0, 120, 999, 1_500, 42_195] {
                #expect(DaysText.distance(metres, locale: locale) == DayFormat.distance(metres, locale: locale))
            }
            let figures = DayFigure.all(DayStats(points: []), includeMean: true, locale: locale)
            #expect(figures.first { $0.title == "Distance" }?.value == DaysText.distance(0, locale: locale))
            #expect(DaysText.speed(10, locale: locale) == DayFormat.speed(10, locale: locale))
        }
        #expect(DayFormat.usesMiles(uk) && DayFormat.usesMiles(us) && !DayFormat.usesMiles(metric))
    }

    @Test func anUnknownSpeedIsADash() {
        #expect(DaysText.speed(nil, locale: uk) == "-" && DaysText.speed(-1, locale: uk) == "-")
        #expect(DayFormat.speed(-1, locale: metric) == "-")
        #expect(DaysText.spokenSpeed(-1, locale: metric) == "Not available")
        #expect(DayFormat.speedSpoken(-1, locale: metric) == "not available")
    }
}

/// Item 2: the Stop alerts row shows only while alerts are off or were never asked.
@Suite struct StopAlertsRowTests {
    @Test func theRowShowsOnlyWhenSomethingCanBeDone() {
        #expect(StopAlertsText.showsRow(.refused) && StopAlertsText.showsRow(.notAsked))
        #expect(!StopAlertsText.showsRow(.granted) && !StopAlertsText.showsRow(.limited) && !StopAlertsText.showsRow(nil))
        #expect(StopAlertsText.value(.refused) == "Off" && StopAlertsText.value(.notAsked) == "Not requested")
    }
}

/// Item 6 and 9 Dec review F3: Diagnostics (Stop and exit, Exit in Background, exports) is for debug builds and
/// installs with a provisioning profile (Xcode, development, ad hoc). TestFlight and App Store installs, App
/// Review's included, never show it, whatever their receipt is called.
@Suite struct DiagnosticsAccessTests {
    @Test func onlyDebugAndProvisionedInstallsShowDiagnostics() {
        #expect(!DiagnosticsAccess.isAvailable(debug: false, hasProvisioningProfile: false))
        #expect(DiagnosticsAccess.isAvailable(debug: false, hasProvisioningProfile: true))
        #expect(DiagnosticsAccess.isAvailable(debug: true, hasProvisioningProfile: false))
        // The test host is a debug simulator build.
        #expect(DiagnosticsAccess.isAvailable)
    }
}

/// Build 13 Days states: "Offline" only on a known disconnection, "Hub unreachable" otherwise.
@Suite struct DaysStateTextTests {
    @Test func unavailableWithoutSavedDays() {
        let offline = DaysStateText.unavailable(offline: true)
        #expect(offline.title == "Offline" && offline.detail == "No saved days on this iPhone.")
        let unreachable = DaysStateText.unavailable(offline: false)
        #expect(unreachable.title == "Hub unreachable" && unreachable.detail == "Days could not be loaded.")
    }

    @Test func savedNoticeCause() {
        #expect(DaysStateText.savedReason(.unreachable, offline: true) == "Offline")
        #expect(DaysStateText.savedReason(.unreachable, offline: false) == "Hub unreachable")
        #expect(DaysStateText.savedReason(.slow, offline: true) == "Hub catching up")
        #expect(DaysStateText.savedReason(.notPaired, offline: true).hasPrefix("Pairing needed"))
    }

    @MainActor @Test func modelRecordsTheConnectionWhenTheResultArrives() async {
        var offline = true
        let model = DaysModel(
            history: DaysUITestHistory(base: NoHistory(), mode: .unreachable), zones: nil, isOffline: { offline })
        await model.load()
        #expect(model.phase == .failed && model.offline)
        offline = false
        await model.load()
        #expect(model.phase == .failed && !model.offline)
    }

    @MainActor @Test func emptySuccessIsNotAnError() async {
        let model = DaysModel(history: DaysUITestHistory(base: NoHistory(), mode: .empty), zones: nil, isOffline: { false })
        await model.load()
        #expect(model.phase == .ready && model.days.isEmpty && !model.isSaved)
    }
}

/// A history that is never read: the UI-test stand-ins answer before reaching it.
private struct NoHistory: HistoryReading {
    struct Unused: Error {}
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw Unused() }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw Unused() }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw Unused() }
    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
}
