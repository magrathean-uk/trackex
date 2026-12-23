import Foundation
import SystemConfiguration

/// One pairing invitation: the exact JSON line the phone's scanner reads, and its expiry.
struct HubInvitation {
    let line: String
    let hubURL: String
    let tlsPin: String
    let expiresAt: Date

    init(line: String) throws {
        struct Wire: Decodable {
            let hubUrl: String
            let tlsPin: String
            let expiresAt: String
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let wire = try? decoder.decode(Wire.self, from: Data(line.utf8)) else {
            throw HubError("The hub did not return an invitation.")
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        guard let expires = formatter.date(from: wire.expiresAt) ?? plain.date(from: wire.expiresAt) else {
            throw HubError("The invitation has no readable expiry.")
        }
        self.line = line
        hubURL = wire.hubUrl
        tlsPin = wire.tlsPin
        expiresAt = expires
    }
}

/// The hub as a per-user LaunchAgent in the `gui/<uid>` domain, driven through `launchctl` and the
/// embedded `trackex-hub` binary. Holds no mutable state, so it is safe to use from any queue.
final class HubService: Sendable {
    static let launchctl = "/bin/launchctl"
    static let caffeinate = "/usr/bin/caffeinate"
    static let inviteMinutes = 15

    let env: HubEnvironment

    init(env: HubEnvironment) { self.env = env }

    // MARK: Property list

    /// The LaunchAgent: run `serve` at login, restart after a crash (not after a clean exit),
    /// private file mode for anything it creates. Keep-awake wraps the hub in `caffeinate -i`:
    /// caffeinate execs the hub in the job's own pid (launchd still signals and watches the hub
    /// itself) and holds an idle-sleep assertion from a child until the hub exits, so keep-awake
    /// works without the menu-bar app open. The app's version is in the environment only so that
    /// the plist of another version differs; the hub does not read it.
    func propertyList(keepAwake: Bool) -> [String: Any] {
        let hub = [env.hubBinary.path, "--config", env.configFile.path, "serve"]
        var plist: [String: Any] = [
            "Label": env.label,
            "ProgramArguments": keepAwake ? [Self.caffeinate, "-i"] + hub : hub,
            "EnvironmentVariables": ["TRACKEX_HUB_APP_VERSION": env.appVersion],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Standard",
            "ThrottleInterval": 30,
            "ExitTimeOut": 30,
            "Umask": 0o077,
            "StandardOutPath": env.standardOutLog.path,
            "StandardErrorPath": env.standardErrorLog.path
        ]
        if let identifier = env.bundleIdentifier {
            plist["AssociatedBundleIdentifiers"] = [identifier]
        }
        return plist
    }

    func installedPropertyList() -> [String: Any]? {
        guard let data = try? Data(contentsOf: env.plistFile),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              value["Label"] as? String == env.label else { return nil }
        return value
    }

    var isInstalled: Bool { installedPropertyList() != nil }

    var keepAwakeInstalled: Bool {
        (installedPropertyList()?["ProgramArguments"] as? [String])?.first == Self.caffeinate
    }

    var configExists: Bool { FileManager.default.fileExists(atPath: env.configFile.path) }

    func writePropertyList(keepAwake: Bool) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: env.launchAgentsDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: env.logDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let data = try PropertyListSerialization.data(fromPropertyList: propertyList(keepAwake: keepAwake),
                                                      format: .xml, options: 0)
        try data.write(to: env.plistFile, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: env.plistFile.path)
    }

    /// The hub program the installed plist runs (after a keep-awake `caffeinate -i`).
    var installedProgram: String? {
        guard let arguments = installedPropertyList()?["ProgramArguments"] as? [String] else { return nil }
        let words = arguments.first == Self.caffeinate ? Array(arguments.dropFirst(2)) : arguments
        return words.first
    }

    /// Nil when this app may manage the installed service; otherwise who runs it and what to do.
    /// One owner rule, the same as `trackex-hub setup`: a service whose program still exists and is
    /// not this app's hub belongs to that other install (`trackex-hub setup`, or another copy of
    /// the app) and is left alone; a service whose program is gone (a moved app) is taken over.
    func foreignOwner() -> String? {
        guard let program = installedProgram else { return nil }
        let own = env.hubBinary.resolvingSymlinksInPath().standardizedFileURL.path
        let theirs = URL(fileURLWithPath: program).resolvingSymlinksInPath().standardizedFileURL.path
        guard theirs != own, FileManager.default.fileExists(atPath: theirs) else { return nil }
        let appSuffix = "/Contents/MacOS/trackex-hub"
        if theirs.hasSuffix(".app" + appSuffix) {
            let app = String(theirs.dropLast(appSuffix.count))
            return "Another copy of Trackex Hub (\(app)) runs the hub, so this copy leaves it alone. "
                + "Open that copy and choose Remove Hub Service, or delete it, then open this one again."
        }
        return "The hub was installed with trackex-hub setup and runs \(theirs), so this app leaves "
            + "it alone. To manage the hub from this app, run trackex-hub setup --uninstall in Terminal "
            + "(it keeps your data), then choose Start Hub."
    }

    private func requireOwnership() throws {
        if let owner = foreignOwner() { throw HubError(owner) }
    }

    /// True when the installed plist no longer matches this app (moved, or updated in place:
    /// the path stays the same then, and only the version tells).
    var installedPlistIsStale: Bool {
        guard let installed = installedPropertyList() else { return false }
        let desired = propertyList(keepAwake: keepAwakeInstalled)
        return !NSDictionary(dictionary: installed).isEqual(to: desired)
    }

    // MARK: launchd

    var isLoaded: Bool { job() != nil }

    /// What launchd says about the hub's job, or nil when it is not loaded.
    func job() -> HubJob? {
        guard let result = try? ProcessRunner.run(Self.launchctl, ["print", env.serviceTarget], timeout: 15),
              result.succeeded else { return nil }
        return HubJob(launchctlPrint: result.output)
    }

    /// The last line the hub wrote to its log.
    func lastLogLine() -> String? {
        guard let file = try? FileHandle(forReadingFrom: env.standardErrorLog) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        try? file.seek(toOffset: size > HubLog.tailBytes ? size - HubLog.tailBytes : 0)
        guard let tail = try? file.readToEnd() else { return nil }
        return HubLog.lastLine(of: tail)
    }

    /// Installs or refreshes the plist and starts the hub; a stopped (disabled) hub is enabled
    /// again so it also starts at the next login.
    func start(keepAwake: Bool? = nil) throws {
        if let problem = env.locationProblem() { throw HubError(problem) }
        try requireOwnership()
        try ensureConfig()
        let awake = keepAwake ?? keepAwakeInstalled
        if !isInstalled || installedPlistIsStale || awake != keepAwakeInstalled {
            if isLoaded { try bootout() }
            try writePropertyList(keepAwake: awake)
        }
        try launchctl(["enable", env.serviceTarget])
        if isLoaded {
            try launchctl(["kickstart", env.serviceTarget])
        } else {
            try launchctl(["bootstrap", env.domain, env.plistFile.path])
        }
    }

    /// Stops the hub and keeps it stopped across logins until Start.
    func stop() throws {
        try requireOwnership()
        if isLoaded { try bootout() }
        try launchctl(["disable", env.serviceTarget])
    }

    /// Restarts a running hub with or without keep-awake; a stopped hub only gets the new plist.
    func setKeepAwake(_ keepAwake: Bool) throws {
        try requireOwnership()
        if isLoaded {
            try start(keepAwake: keepAwake)
        } else if isInstalled {
            // As in `start`: the plist must never name a program on the DMG or a translocated copy.
            if let problem = env.locationProblem() { throw HubError(problem) }
            try writePropertyList(keepAwake: keepAwake)
        }
    }

    /// Stops the hub and removes its LaunchAgent; the data stays.
    func removeService() throws {
        try requireOwnership()
        if isLoaded { try bootout() }
        if FileManager.default.fileExists(atPath: env.plistFile.path) {
            try FileManager.default.removeItem(at: env.plistFile)
        }
        // Clears a disabled override left by Stop, so a later install starts normally.
        try? launchctl(["enable", env.serviceTarget])
    }

    /// Removes the service, then the database, certificate, config and logs. The hub itself
    /// deletes the data directory (`remove-data`) under the lock every hub holds on its database,
    /// so a hub started from the same config outside this app (`serve` in a terminal) keeps its
    /// files: the deletion is refused while it runs.
    func deleteData() throws {
        try removeService()
        let home = env.home.standardizedFileURL.path
        let directories = [env.dataDirectory, env.logDirectory].map { $0.standardizedFileURL.path }
        for path in directories {
            guard path.hasPrefix("/"), path != "/", path != home, path.split(separator: "/").count >= 3 else {
                throw HubError("Refusing to delete \(path).")
            }
        }
        if FileManager.default.fileExists(atPath: env.dataDirectory.path) {
            let result = try hub(["remove-data", "--yes"], timeout: 60)
            guard result.succeeded else {
                throw HubError("The hub data was kept: \(result.reason)")
            }
        }
        // The logs hold no database, so no hub lock guards them.
        let logs = env.logDirectory.standardizedFileURL.path
        if FileManager.default.fileExists(atPath: logs) {
            try FileManager.default.removeItem(atPath: logs)
        }
    }

    private func bootout() throws {
        let result = try ProcessRunner.run(Self.launchctl, ["bootout", env.serviceTarget], timeout: 60)
        let deadline = Date().addingTimeInterval(45)
        while isLoaded {
            guard Date() < deadline else {
                throw HubError("The hub did not stop: \(result.reason)")
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private func launchctl(_ arguments: [String]) throws {
        let result = try ProcessRunner.run(Self.launchctl, arguments, timeout: 30)
        guard result.succeeded else {
            throw HubError("launchctl \(arguments[0]) failed: \(result.reason)")
        }
    }

    // MARK: Hub commands

    /// Writes a LAN config on first use. The advertised host is the Mac's Bonjour name, which
    /// survives a DHCP address change; without one the hub picks the LAN address itself.
    func ensureConfig() throws {
        guard !configExists else { return }
        var arguments = ["init", "--port", String(HubEnvironment.defaultPort), "--database", env.databaseFile.path]
        if let name = Self.bonjourHostName() { arguments += ["--advertise-host", name] }
        let result = try hub(arguments)
        guard result.succeeded else { throw HubError("Setting up the hub failed: \(result.reason)") }
    }

    func status() -> HubStatus? {
        guard configExists, let result = try? hub(["status"], timeout: 15), result.succeeded,
              let line = result.output.split(separator: "\n").last else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(HubStatus.self, from: Data(line.utf8))
    }

    /// The raw status line, for `--status`.
    func statusLine() -> String? {
        guard configExists, let result = try? hub(["status"], timeout: 15), result.succeeded else { return nil }
        return result.output.split(separator: "\n").last.map(String.init)
    }

    func invite() throws -> HubInvitation {
        let result = try hub(["invite", "--minutes", String(Self.inviteMinutes)])
        guard result.succeeded, let line = result.output.split(separator: "\n").last else {
            throw HubError("Creating a pairing code failed: \(result.reason)")
        }
        return try HubInvitation(line: String(line))
    }

    /// Ends every code that no phone has used. False when the hub could not do it: such a code still ends at
    /// its own expiry, so nothing waits for this to succeed.
    @discardableResult
    func cancelInvitations() -> Bool {
        (try? hub(["invite", "--cancel"]))?.succeeded == true
    }

    private func hub(_ arguments: [String], timeout: TimeInterval = 30) throws -> ProcessResult {
        try ProcessRunner.run(env.hubBinary.path, ["--config", env.configFile.path] + arguments, timeout: timeout)
    }

    static func bonjourHostName() -> String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return nil }
        return "\(name).local"
    }
}
