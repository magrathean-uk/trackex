import Foundation

/// Where the per-user hub lives and what launchd calls it. Every path can be redirected through
/// an environment variable so the package test runs a throwaway service beside, never over, a
/// real install. The app itself never sets these.
struct HubEnvironment {
    static let defaultLabel = "com.magrathean.trackex.hub"
    static let defaultPort = 8443

    let label: String
    let bundleIdentifier: String?
    /// The app's version and build, which the LaunchAgent carries so an update in place shows.
    let appVersion: String
    let hubBinary: URL
    let dataDirectory: URL
    let launchAgentsDirectory: URL
    let logDirectory: URL
    let home: URL
    let uid: uid_t

    var configFile: URL { dataDirectory.appendingPathComponent("config.toml") }
    var databaseFile: URL { dataDirectory.appendingPathComponent("trackex.sqlite") }
    var plistFile: URL { launchAgentsDirectory.appendingPathComponent("\(label).plist") }
    var standardOutLog: URL { logDirectory.appendingPathComponent("hub.out.log") }
    var standardErrorLog: URL { logDirectory.appendingPathComponent("hub.err.log") }
    var domain: String { "gui/\(uid)" }
    var serviceTarget: String { "\(domain)/\(label)" }

    static func current(environment: [String: String] = ProcessInfo.processInfo.environment,
                        bundle: Bundle = .main) throws -> HubEnvironment {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let library = home.appendingPathComponent("Library", isDirectory: true)
        func path(_ key: String, _ fallback: URL) -> URL {
            guard let value = environment[key], value.hasPrefix("/") else { return fallback }
            return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        }
        let label = environment["TRACKEX_HUB_LABEL"] ?? defaultLabel
        guard isValidLabel(label) else { throw HubError("TRACKEX_HUB_LABEL is not a valid launchd label.") }
        let binary = bundle.bundleURL.standardizedFileURL
            .appendingPathComponent("Contents/MacOS/trackex-hub", isDirectory: false)
        let version = ["CFBundleShortVersionString", "CFBundleVersion"]
            .compactMap { bundle.object(forInfoDictionaryKey: $0) as? String }
            .joined(separator: "-")
        return HubEnvironment(
            label: label,
            bundleIdentifier: bundle.bundleIdentifier,
            appVersion: version,
            hubBinary: binary,
            dataDirectory: path("TRACKEX_HUB_DATA_DIR",
                                library.appendingPathComponent("Application Support/Trackex Hub", isDirectory: true)),
            launchAgentsDirectory: path("TRACKEX_HUB_LAUNCH_AGENTS_DIR",
                                        library.appendingPathComponent("LaunchAgents", isDirectory: true)),
            logDirectory: path("TRACKEX_HUB_LOG_DIR",
                               library.appendingPathComponent("Logs/Trackex Hub", isDirectory: true)),
            home: home,
            uid: getuid()
        )
    }

    static func isValidLabel(_ label: String) -> Bool {
        guard let first = label.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        return label.count <= 128 && label.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Nil when the hub binary can run from where the app is; otherwise why not. A LaunchAgent
    /// points at the binary inside the app, so the app must sit somewhere stable and writable
    /// by its owner only: not the DMG, not an App Translocation copy.
    func locationProblem() -> String? {
        let path = hubBinary.path
        let move = "Move Trackex Hub to the Applications folder and open it again."
        if path.contains("/AppTranslocation/") { return move }
        let values = try? hubBinary.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        if values?.volumeIsReadOnly == true { return move }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return "The hub program is missing from the app. Download Trackex Hub again."
        }
        return nil
    }
}

struct HubError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
