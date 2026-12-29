import Foundation
import TrackexCore
import TrackexTracking

/// What the re-arm paths ask of iOS, and how long they wait for a fix; tests answer for the simulator.
struct RearmSystem {
    var locationAnswer: @MainActor (PermissionRequester) -> PermissionAnswer
    var permissionCause: @MainActor () -> MapStopCause?
    var fixWait: Duration

    @MainActor static var live: Self {
        Self(
            locationAnswer: { $0.locationAnswer() },
            permissionCause: {
                MapStopCause.current(location: PermissionRequester.currentLocationSetting(), runtimeStopped: false)
            },
            fixWait: AppModel.rearmFixWait)
    }
}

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
    /// persisting cause and Fix are. While a reset holds recording until onboarding is finished, an alert left
    /// from before it does nothing, as on every other path that starts the engine.
    func handleNotificationTap(reason raw: String?) async {
        guard let raw, let reason = WatchdogReason(rawValue: raw), !router.recordingHeld else { return }
        switch await services.watchdog.handleTap(reason) {
        // Restarts even a silent stream or a zone sleep (it reopens or wakes); only once Location was answered.
        case .rearmTracking:
            // A reset that began during that wait has stopped the engine; a restart would reopen it and the
            // reset would never finish.
            guard !resetting else { return }
            // Read after the wait: only a fix from the restarted recording counts as its recovery.
            let fixesBefore = services.watchdog.usableFixes
            let answered = rearmSystem.locationAnswer(permissions) != .notAsked
            let outcome = answered ? services.engine.restart(.tap) : nil
            let permissionCause = rearmSystem.permissionCause()
            let restarted = outcome.map { $0 != .blocked } ?? false
            if !Self.rearmSucceeded(restarted: restarted, permissionCause: permissionCause) {
                trackingEvidence.recoveryRefused(at: .now)
                settingsFocusPending = true
            } else {
                // Not awaited here: the tap's handler returns at once. A stream that reopened but gave no
                // usable fix is not a success, so Settings opens at Fix.
                watchRestart(fixesBefore: fixesBefore) { [weak self] in self?.settingsFocusPending = true }
            }
        case .openLocationSettings:
            settingsFocusPending = true
            PermissionRequester.openSystemSettings()
        }
        refreshRuntimeStop()
    }

    /// Records a restart in progress and waits `rearmFixWait` for its first usable fix. The wait ending with no
    /// fix marks the restart stalled (Settings then says so and keeps Fix); a fix that arrives first clears it.
    /// Shared by the notification tap and Fix, so both show the same progress and outcome (#286). Only the newest
    /// restart's wait can mark it stalled: an older wait ends sooner and would cut the newer one's short.
    private func watchRestart(fixesBefore: Int, onStall: @escaping @MainActor () -> Void = {}) {
        trackingEvidence.recoveryBegan(at: .now)
        restartGeneration += 1
        let generation = restartGeneration
        let watchdog = services.watchdog
        let wait = rearmSystem.fixWait
        Task { [weak self] in
            let arrived = await watchdog.usableFix(since: fixesBefore, within: wait)
            guard let self else { return }
            if !arrived, generation == self.restartGeneration {
                self.trackingEvidence.recoveryWaitEnded()
                onStall()
            }
            self.refreshRuntimeStop()
        }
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
        // As for the notification tap: a retiring model restarts nothing, and the fix count is read here.
        guard !resetting else { return }
        let fixesBefore = services.watchdog.usableFixes
        if rearmSystem.locationAnswer(permissions) != .notAsked, services.engine.restart(.tap) != .blocked {
            watchRestart(fixesBefore: fixesBefore)
        } else {
            trackingEvidence.recoveryRefused(at: .now)
        }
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
            self.recordSession("stop_relaunch_services_exit", waited: waited)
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
