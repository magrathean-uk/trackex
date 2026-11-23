import Foundation

extension AppModel {
    /// A commit or a notification centre call that never returns must not keep the app open: "Stop and
    /// exit" exits after this many seconds whatever is still running, and says so in the log.
    static let stopExitSeconds = 5

    /// For the device checks: stops the engine (no relaunch services) and the pause region, waits for the
    /// last commit and the watchdog's stop (which takes back a stopped alert, even one being scheduled),
    /// then exits; after `stopExitSeconds` it exits anyway (`waited` is `complete` or `timed_out`).
    func stopRelaunchServicesAndExit() {
        let engine = services.engine, log = services.log
        engine.stop()
        engine.stopPauseRegion()
        let watchdogStopped = services.watchdog.trackingStopped()
        let finish = { (waited: String) in
            self.recordSession("stop_relaunch_services_exit", withFix: false, waited: waited)
            log.flush()
            exit(0)
        }
        Task {
            try? await Task.sleep(for: .seconds(Self.stopExitSeconds))
            finish("timed_out")
        }
        Task {
            await engine.finished()
            await watchdogStopped.value
            finish("complete")
        }
    }
}
