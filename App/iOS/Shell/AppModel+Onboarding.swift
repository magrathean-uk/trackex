import Foundation
import TrackexCore
import TrackexHubClient
import TrackexImport
import TrackexUI

// First run's state on the shell: the saved page, the live facts the flow reconciles against, the end of
// onboarding, and the read-only accessors the pages need, so no page edits AppModel.swift.

extension ShellRouter {
    static let onboardingPageKey = "shell.onboardingPage"
    static let onboardingHubDeferredKey = "shell.onboardingHubDeferred"
    /// Kept when onboarding finishes, so leaving sample data later does not ask again.
    static let onboardingTrackingPassedKey = "shell.onboardingTrackingPassed"

    /// The onboarding page reached before the app last closed; nil on a first launch and after finishing.
    var savedOnboarding: OnboardingFlowState.Saved? {
        guard let page = OnboardingPageID(rawValue: defaults.integer(forKey: Self.onboardingPageKey)) else { return nil }
        return OnboardingFlowState.Saved(
            page: page, hubDeferred: defaults.bool(forKey: Self.onboardingHubDeferredKey),
            trackingPassed: defaults.bool(forKey: Self.onboardingTrackingPassedKey))
    }

    func saveOnboarding(_ saved: OnboardingFlowState.Saved) {
        defaults.set(saved.page.rawValue, forKey: Self.onboardingPageKey)
        defaults.set(saved.hubDeferred, forKey: Self.onboardingHubDeferredKey)
        defaults.set(saved.trackingPassed, forKey: Self.onboardingTrackingPassedKey)
    }

    func clearSavedOnboarding() {
        defaults.removeObject(forKey: Self.onboardingPageKey)
        defaults.removeObject(forKey: Self.onboardingHubDeferredKey)
    }
}

extension AppModel {
    /// The live facts for `OnboardingFlowState`. The pairing is read first (it waits for the hub client); the
    /// zone and Location facts are read after it, so they are current when the flow uses them.
    func onboardingFacts() async -> OnboardingFacts {
        let paired = await isPaired()
        return OnboardingFacts(
            locationAnswered: permissions.locationSetting().isAnsweredDefinitely, paired: paired,
            zonesSettled: zonesSettled, healthAvailable: healthAvailable)
    }

    /// Ends first run on the Map tab (page 9). "Continue Anyway" on Tracking promised a reminder: the Location
    /// check is skipped until onboarding is finished, so it runs now instead of at the next foreground.
    func finishOnboarding() {
        let wasHeld = router.recordingHeld
        router.finishOnboarding()
        if wasHeld { startTrackingIfAllowed() }
        checkLocationAccess()
    }

    /// "Try with Sample Data" on Welcome: sample data on, then the Map tab. False when the phone is paired or
    /// holds anything (`DemoMode.enter()`); onboarding then stays where it is.
    func trySampleData() async -> Bool {
        guard await services.demo.enter() else { return false }
        finishOnboarding()
        return true
    }

    // MARK: Pages

    /// Whether this device has Health at all; page 7 skips its offer without it.
    var healthAvailable: Bool { ImportRuntime.shared(for: environment).access.available }

    /// The one Import screen model: Health access, the running Health import and its progress.
    var healthImport: ImportModel { ImportRuntime.shared(for: environment).model }

    /// True while notifications were never asked; the hand-off at the end of page 8 asks only then.
    func notificationsNeedAsking() async -> Bool {
        await permissions.notificationAnswer() == .notAsked
    }

    /// The stop-alert permission prompt; the map opens whatever the answer.
    func requestNotifications() async {
        _ = await permissions.requestNotifications()
        await refreshNotificationAnswer()
    }
}

/// What the Loading page (8) watches: the history read, an opted-in Health import, the outbox drain and, once
/// v1.1 is merged, the tile refresh. `AppModel` is the live source; tests pass a fake.
@MainActor
protocol OnboardingLoadingSource: AnyObject {
    /// Reads the all-time history the map draws first (served or saved copy); returns the number of days.
    func readHistory() async throws -> Int
    /// True while a Health import runs (started on page 7, by launch or by background delivery).
    var healthImportRunning: Bool { get }
    /// The running Health import's progress; nil until its total is known.
    var healthImportProgress: HealthImportProgress? { get }
    /// The cause of the Health import's last failure (nil while it runs or when it did not fail).
    var healthImportFailure: String? { get }
    /// Starts the Health import again from a fresh preview; returns once it is running or after a short wait.
    func retryHealthImport() async
    /// The upload queue as last reported; nil before the first report.
    var outboxStatus: OutboxStatus? { get }
    /// The queue read now; nil when it could not be read (unknown, never taken as empty).
    func readOutboxStatus() async -> OutboxStatus?
    /// One flush of the upload queue; returns when it stops (empty, or the hub unreachable).
    func drainOutbox() async
    /// False on a build without the tile stage (before v1.1); the page then leaves the stage out.
    var tileRefreshAvailable: Bool { get }
    /// Refreshes the map tiles; returns when done.
    func refreshTiles() async throws
}

extension OnboardingLoadingSource {
    func readOutboxStatus() async -> OutboxStatus? { outboxStatus }
    var healthImportFailure: String? { nil }
    func retryHealthImport() async {}
    var tileRefreshAvailable: Bool { false }
    func refreshTiles() async throws {}
}

extension AppModel: OnboardingLoadingSource {
    func readHistory() async throws -> Int {
        try await environment.history.tracks(period: .all, level: MapSimplification.coarsest).value.days.count
    }

    var healthImportRunning: Bool { healthImport.healthRunning }
    var healthImportProgress: HealthImportProgress? { healthImport.healthProgress }

    var healthImportFailure: String? { healthImport.errors.last { $0.hasPrefix("Health") } }

    func retryHealthImport() async {
        let importer = healthImport
        _ = await HealthImportStart.run(
            prepare: {
                guard importer.previews.health == nil else { return }
                await importer.previewHealth()
            },
            previewReady: { importer.previews.health != nil },
            confirm: { await importer.confirmHealthPreview() },
            importRunning: { importer.healthRunning })
    }

    func drainOutbox() async {
        await services.outbox.flush(trigger: .relaunch)
    }

    func readOutboxStatus() async -> OutboxStatus? { try? await services.outbox.status() }
}
