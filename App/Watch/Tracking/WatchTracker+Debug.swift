import Foundation

extension WatchTracker {
    /// Debug builds only: the launch argument `-trackex-skip-permission-prompts` leaves the location and
    /// notification prompts unasked, so the design screenshots (tools/e2e/watch-shots.sh) show the status
    /// screen, which simctl cannot clear the prompts from. Always false in a release build.
    static var skipsPermissionPrompts: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-trackex-skip-permission-prompts")
        #else
        return false
        #endif
    }
}
