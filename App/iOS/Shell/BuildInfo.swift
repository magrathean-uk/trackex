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

    /// "1.0.2 (20)": `CFBundleShortVersionString` and `CFBundleVersion`; "unknown" for a part that is absent.
    static func versionText(info: [String: Any]) -> String {
        func read(_ key: String) -> String {
            (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        }
        return "\(read("CFBundleShortVersionString")) (\(read("CFBundleVersion")))"
    }

    static var versionText: String { versionText(info: Bundle.main.infoDictionary ?? [:]) }

    /// Debug builds only: the launch argument `-trackex-store-shots` leaves the Version row out of the App Store
    /// pictures, where an unsigned simulator build number means nothing to a customer.
    static var hidesVersionRow: Bool {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("-trackex-store-shots")
        #else
            false
        #endif
    }
}

/// The SF Symbols of Settings > About, one each (the Hub row keeps `link`).
enum AboutSymbols {
    static let version = "number"
    static let licences = "doc.text"
    static let privacy = "lock"
    static let support = "questionmark.circle"
    static let sourceCode = "chevron.left.forwardslash.chevron.right"
}
