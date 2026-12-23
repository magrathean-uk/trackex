import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient
import TrackexTracking

extension AppServices {
    /// The silent-tracking watchdog over the shared tracking state and the region monitor.
    static func makeWatchdog(
        tracking: WatchdogTrackingState, regionMonitor: CoreLocationWatchdogRegionMonitor,
        location: CoreLocationSampleSource, defaults: UserDefaults, log: any DiagnosticsLog
    ) -> PhoneWatchdog {
        regionMonitor.log = log
        return PhoneWatchdog(
            centre: UserNotificationsWatchdogCentre(), episode: UserDefaultsWatchdogEpisodeStore(defaults: defaults),
            regionMonitor: regionMonitor, recentPoint: { tracking.lastRecordedAt },
            engineState: { tracking.engineState }, restart: { tracking.restart($0) },
            restoreSleep: tracking.restoreProbedSleep(probe:),
            noteOutside: { tracking.noteOutside(at: $0) }, settled: tracking.settled,
            currentAuthorization: { location.authorization() }, log: log,
            holdTime: { body in try? await BackgroundTimeGrant.run(named: "trackex.watchdog", body) })
    }

    static func followTracking(
        _ engine: PhoneTrackingEngine, with tracking: WatchdogTrackingState, watchdog: PhoneWatchdog,
        lastFix: @escaping @Sendable (Coordinate) async -> Void
    ) {
        tracking.engine = engine
        engine.onRecorded = tracking.receipts(watchdog: watchdog, lastFix: lastFix)
        // The pre-armed silent-tracking alert follows the engine: armed while it records movement, taken back
        // when it pauses, sleeps in a zone or is stopped.
        engine.onActivity = { [weak watchdog] activity in watchdog?.trackingActivityChanged(activity) }
        // Every usable fix pushes it, stored or not (an open stay stores nothing within its radius).
        engine.onUsableFix = { [weak watchdog] in watchdog?.usableFixReceived() }
    }
}
