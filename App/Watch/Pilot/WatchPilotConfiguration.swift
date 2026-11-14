import Foundation
import TrackexCore
import TrackexWatchSync

/// Shared by the active tracker and host tests. Replaying a version preserves a mode chosen on the
/// watch; a changed version applies the phone's controls, as does the first context after installation.
enum WatchPilotConfiguration {
    static func apply(
        _ context: PhoneContext, policy: inout WatchTrackingPolicy, appliedVersion: inout Int?
    ) -> [WatchTrackingPolicy.Action] {
        let mode = context.configVersion != appliedVersion ? context.mode : policy.mode
        appliedVersion = context.configVersion
        return policy.handle(.configure(mode: mode, staleAfter: TimeInterval(context.staleAfterSeconds)), at: Date())
    }
}
