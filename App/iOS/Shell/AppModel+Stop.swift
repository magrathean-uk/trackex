import Foundation
import TrackexCore

extension AppModel {
    /// Reads the confirmed runtime stop again (episode change, foreground, Fix).
    func refreshRuntimeStop() {
        let forced = UITestArguments.value(of: UITestArguments.tracking) == "paused"
        runtimeStopped = forced || (services.watchdog.isStoppedEpisodeOpen && !isZoneSleeping)
    }

    /// The engine's healthy zone sleep (or the UI tests' stand-in for it).
    var isZoneSleeping: Bool {
        services.engine.isZoneSleeping || UITestArguments.value(of: UITestArguments.tracking) == "zoneSleep"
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
