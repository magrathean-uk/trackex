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

    // MARK: Words

    /// The card in Settings tells only a phone that may still get zones back to wait for them.
    @Test func theZonesCardWaitsForICloudOnlyWhileZonesMayStillArrive() {
        for backup in [nil, .unknown, .notSaved(reason: "test"), .unreadable] as [ZoneBackup.Backup?] {
            #expect(ZoneRestoreText.card(backup: backup, zoneCount: 0).detail.hasPrefix("Waiting for your zones"))
        }
        #expect(!ZoneRestoreText.card(backup: .empty, zoneCount: 0).detail.contains("Waiting"))
        #expect(ZoneRestoreText.card(backup: .saved, zoneCount: 1).detail.contains(ZoneRestoreText.doneAddingZones))
    }
}
