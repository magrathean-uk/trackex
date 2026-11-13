import Foundation
import TrackexCore

enum BuildInfo {
    /// `CFBundleVersion` and `TrackexCommit` from Info.plist; "unknown" when absent.
    static func identity(bundle: Bundle = .main) -> BuildIdentity {
        let info = bundle.infoDictionary ?? [:]
        let number = (info["CFBundleVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        let commit = (info["TrackexCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        return BuildIdentity(device: .phone, buildNumber: number, commit: commit)
    }
}
