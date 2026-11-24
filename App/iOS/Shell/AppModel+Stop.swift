import Foundation
import TrackexCore
import TrackexTracking

extension AppModel {
    /// Reads the confirmed runtime stop again (episode change, foreground, Fix).
    func refreshRuntimeStop() {
        let forced = UITestArguments.value(of: UITestArguments.tracking) == "paused"
        let sleeping = isZoneSleeping
        if zoneSleeping != sleeping { zoneSleeping = sleeping }
        runtimeStopped = forced || (services.watchdog.isStoppedEpisodeOpen && !sleeping)
    }

    /// Foreground and Settings: a "Tracking is off" alert that fired while the engine is idle and not in a
    /// zone sleep opens a stopped episode first, so Settings shows Stopped with Fix.
    func refreshRuntimeStopChecked() async {
        await services.watchdog.reconcileFiredSilentAlert()
        refreshRuntimeStop()
    }

    /// The engine's healthy zone sleep (or the UI tests' stand-in for it).
    var isZoneSleeping: Bool {
        services.engine.isZoneSleeping || UITestArguments.value(of: UITestArguments.tracking) == "zoneSleep"
    }

    /// A watchdog notification tap: re-arms tracking or opens the Location settings.
    /// A re-arm that restarted the engine with Location fine and then received a usable fix leaves the
    /// remembered tab and stack in place; anything else shows Settings at the tracking card, where the
    /// persisting cause and Fix are.
    func handleNotificationTap(reason raw: String?) async {
        guard let raw, let reason = WatchdogReason(rawValue: raw) else { return }
        let fixesBefore = services.watchdog.usableFixes
        switch await services.watchdog.handleTap(reason) {
        // Restarts even a silent stream or a zone sleep (it reopens or wakes); only once Location was answered.
        case .rearmTracking:
            let outcome = permissions.locationAnswer() != .notAsked ? services.engine.restart(.tap) : nil
            let permissionCause = MapStopCause.current(
                location: PermissionRequester.currentLocationSetting(), runtimeStopped: false)
            let restarted = outcome.map { $0 != .blocked } ?? false
            if !Self.rearmSucceeded(restarted: restarted, permissionCause: permissionCause) {
                settingsFocusPending = true
            } else {
                // Not awaited here: the tap's handler returns at once. A stream that reopened but gave no
                // usable fix is not a success, so Settings opens at Fix.
                let watchdog = services.watchdog
                Task { [weak self] in
                    guard await !watchdog.usableFix(since: fixesBefore, within: Self.rearmFixWait), let self else { return }
                    self.settingsFocusPending = true
                    self.refreshRuntimeStop()
                }
            }
        case .openLocationSettings:
            settingsFocusPending = true
            PermissionRequester.openSystemSettings()
        }
        refreshRuntimeStop()
    }

    /// How long a tap's re-arm has to deliver its first usable fix before it counts as failed.
    static let rearmFixWait: Duration = .seconds(30)

    /// The engine took the restart (it ran and was not blocked by an explicit stop) and no permission stands
    /// in the way.
    nonisolated static func rearmSucceeded(restarted: Bool, permissionCause: MapStopCause?) -> Bool {
        restarted && permissionCause == nil
    }

    /// Hands the pending notification focus to the tabs once.
    func takeSettingsFocus() -> Bool {
        guard settingsFocusPending else { return false }
        settingsFocusPending = false
        return true
    }

    /// The existing re-arm action, as a "Tap to resume" notification tap runs it: the watchdog takes the
    /// stopped alerts back and the engine restarts (only once Location was answered). Only a recorded point
    /// closes the episode, which then clears the badge.
    func rearmTracking() async {
        _ = await services.watchdog.handleTap(.notRunningWhileMoving)
        if permissions.locationAnswer() != .notAsked { services.engine.restart(.tap) }
        refreshRuntimeStop()
    }

    /// A commit or a notification centre call that never returns must not keep the app open: "Stop and
    /// exit" exits after this many seconds whatever is still running (the diagnostics flush included), and
    /// says so in the log.
    static let stopExitSeconds = 5

    /// For the device checks: stops the engine (no relaunch services) and the pause region, waits for the
    /// last commit and the watchdog's stop (which takes back a stopped alert, even one being scheduled),
    /// then exits; after `stopExitSeconds` it exits anyway (`waited` is `complete` or `timed_out`).
    func stopRelaunchServicesAndExit() {
        let engine = services.engine, log = services.log
        engine.stop()
        engine.stopPauseRegion()
        let watchdogStopped = services.watchdog.trackingStopped()
        // `finish` blocks the main actor until it exits, so the other path never runs a second one.
        let finish = { (waited: String) in
            self.recordSession("stop_relaunch_services_exit", withFix: false, waited: waited)
            // The flush is bounded too: a diagnostics writer stalled on disk I/O must not keep the app open.
            _ = log.flush(within: .seconds(Self.flushSeconds))
            exit(0)
        }
        Task {
            try? await Task.sleep(for: .seconds(Self.stopExitSeconds - Self.flushSeconds))
            finish("timed_out")
        }
        Task {
            await engine.finished()
            await watchdogStopped.value
            finish("complete")
        }
    }

    /// The diagnostics flush's share of `stopExitSeconds`.
    static let flushSeconds = 2
}
