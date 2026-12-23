import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import Trackex

/// Page 7 of first run: the zones settle before the Health offer, the Health import is only kicked off (never
/// waited for), and the shared row words.
@Suite @MainActor struct OnboardingHealthPageTests {
    // MARK: Which part shows

    @Test func theZonesComeBeforeHealthWhateverHealthOffers() {
        for available in [true, false] {
            #expect(
                OnboardingHealthStep.step(zonesSettled: false, healthAvailable: available, reviewingZones: false)
                    == .places)
            #expect(
                OnboardingHealthStep.step(zonesSettled: false, healthAvailable: available, reviewingZones: true)
                    == .zones)
        }
    }

    @Test func settledZonesShowTheHealthOfferOrMoveOn() {
        #expect(OnboardingHealthStep.step(zonesSettled: true, healthAvailable: true, reviewingZones: true) == .health)
        #expect(OnboardingHealthStep.step(zonesSettled: true, healthAvailable: false, reviewingZones: false) == .done)
    }

    // MARK: Starting the import

    /// A fake import: `confirm` takes the preview and, after a pause, reports running.
    @MainActor private final class FakeImport {
        var preview = false
        var running = false
        var confirmed = 0
        var confirmDelay: Duration = .zero
        var prepared = 0

        func prepare(makesPreview: Bool) async {
            prepared += 1
            preview = makesPreview
        }

        func confirm() async {
            confirmed += 1
            try? await Task.sleep(for: confirmDelay)
            preview = false
            running = true
        }
    }

    private func start(
        _ fake: FakeImport, makesPreview: Bool, timeout: Duration = .seconds(2)
    ) async -> HealthImportStartOutcome {
        await HealthImportStart.run(
            prepare: { await fake.prepare(makesPreview: makesPreview) }, previewReady: { fake.preview },
            confirm: { await fake.confirm() }, importRunning: { fake.running }, timeout: timeout,
            poll: .milliseconds(5))
    }

    @Test func aReadyPreviewIsConfirmedAndThePageMovesOnOnceTheImportIsRunning() async {
        let fake = FakeImport()
        fake.confirmDelay = .milliseconds(40)
        let started = await start(fake, makesPreview: true)
        #expect(started == .started)
        #expect(fake.confirmed == 1)
        #expect(fake.running)
    }

    @Test func noPreviewStartsNothingAndTheNoteStaysOnThePage() async {
        let fake = FakeImport()
        let started = await start(fake, makesPreview: false)
        #expect(started == .noPreview)
        #expect(fake.confirmed == 0)
        #expect(fake.prepared == 1)
    }

    @Test func aLongImportIsNeverWaitedForButASlowStartDoesNotCountAsStarted() async {
        let fake = FakeImport()
        // The import never reports running within the timeout: the page stops waiting but does not move on.
        fake.confirmDelay = .seconds(3)
        let began = ContinuousClock.now
        let started = await start(fake, makesPreview: true, timeout: .milliseconds(150))
        #expect(started == .slowStart && !started.movesOn)
        #expect(ContinuousClock.now - began < .seconds(5))
    }

    // MARK: Words

    /// The card in Settings tells only a phone that may still get zones back to wait for them.
    @Test func theZonesCardWaitsForICloudOnlyWhileZonesMayStillArrive() {
        for backup in [nil, .unknown, .notSaved(reason: "test"), .unreadable] as [ZoneBackup.Backup?] {
            #expect(ZoneRestoreText.card(backup: backup, zoneCount: 0).detail.hasPrefix("Waiting for your zones"))
        }
        #expect(!ZoneRestoreText.card(backup: .empty, zoneCount: 0).detail.contains("Waiting"))
        #expect(ZoneRestoreText.card(backup: .saved, zoneCount: 1).detail.contains(ZoneRestoreText.doneAddingZones))
    }

    /// docs/design/DESIGN.md: buttons in title case. Only short joining words stay lower case.
    @Test func buttonTitlesAreInTitleCase() {
        let titles = [
            ZoneRestoreText.addZones, ZoneRestoreText.doneAddingZones, ZoneRestoreText.startWithoutZones,
            ZoneRestoreText.noZonesToRestore, ZoneRestoreText.choosePlaces, ZoneRestoreText.addZone,
            ZoneRestoreText.editZones, HubSetupCopy.sendLink, HubSetupCopy.primary, HubSetupCopy.secondary,
            OnboardingCopy.Welcome.primary, OnboardingCopy.Welcome.trySample, OnboardingCopy.Tracking.primary,
            OnboardingCopy.Tracking.secondary, OnboardingCopy.Tracking.openSettings,
            OnboardingCopy.Notifications.primary, OnboardingCopy.Notifications.secondary, OnboardingCopy.Privacy.primary,
            OnboardingCopy.Privacy.privacyNotice, OnboardingHealthPage.primaryTitle(running: false, asked: false),
            OnboardingHealthPage.primaryTitle(running: false, asked: true)
        ]
        let joining: Set<Substring> = ["a", "an", "the", "and", "or", "to", "of", "in", "for", "with"]
        for title in titles {
            for (position, word) in title.split(separator: " ").enumerated() where position == 0 || !joining.contains(word) {
                #expect(word.first?.isUppercase == true, "\(word) in: \(title)")
            }
        }
    }

    @Test func aBlankZoneNameReadsAsUnnamed() {
        #expect(ZoneRestoreText.displayName("  ") == "Unnamed zone")
        #expect(ZoneRestoreText.displayName(" Home ") == "Home")
    }

    @Test func healthProgressCaptionsKeepTheImportScreensWords() {
        #expect(HealthOfferContent.runningCaption(done: 1, total: 40, points: 3) == "1 of 40 workouts, 3 points")
        #expect(HealthOfferContent.checkingCaption(done: 12, total: 40) == "12 of 40 routes read")
    }
}
