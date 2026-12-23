import Darwin
import Foundation
import TrackexCore

/// A `trackex-hub serve` on a loopback port with its database, certificate and logs in a scratch directory.
final class ScratchHub: @unchecked Sendable {
    /// The hub program; `switchBinary(to:)` upgrades or downgrades it in place, as a package upgrade does.
    private(set) var binary: URL
    let directory: URL
    let port: Int
    private var process: Process?
    private var starts = 0
    /// How long `start()` waits for the hub to report listening.
    var readinessTimeout: TimeInterval = 20

    var config: URL { directory.appendingPathComponent("hub.toml") }
    var database: URL { directory.appendingPathComponent("data/trackex.sqlite") }
    private var certificate: URL { directory.appendingPathComponent("data/trackex-hub-cert.pem") }
    private var key: URL { directory.appendingPathComponent("data/trackex-hub-key.pem") }
    private var saved: URL { directory.appendingPathComponent("saved-identity") }

    init(binary: URL, directory: URL) throws {
        self.binary = binary
        self.directory = directory
        port = try freeLoopbackPort()
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("data"), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let toml = "bind = \"127.0.0.1:\(port)\"\ndatabase = \"\(database.path)\"\n"
        try Data(toml.utf8).write(to: config)
    }

    var isRunning: Bool { process != nil }

    /// Runs a different hub build over the same data directory, certificate and port. The hub must be stopped.
    func switchBinary(to other: URL) {
        precondition(!isRunning, "stop the hub before switching its binary")
        binary = other
    }

    /// Puts `copy` in place of the database, as a restore does: the live file and its `-wal` and `-shm` sidecars
    /// are removed first, so no log from the replaced database stays beside the copy. The hub must be stopped.
    func replaceDatabase(with copy: URL) throws {
        precondition(!isRunning, "stop the hub before replacing its database")
        let files = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: database.path + suffix)
            if files.fileExists(atPath: sidecar.path) { try files.removeItem(at: sidecar) }
        }
        try files.copyItem(at: copy, to: database)
    }

    /// Starts the server and returns once it listens; fails if it exits or stays silent, and then leaves no child
    /// running, so callers need no cleanup for a start that threw.
    func start() throws {
        precondition(!isRunning, "hub already running")
        starts += 1
        let logURL = directory.appendingPathComponent("hub-\(starts).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: logURL)
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--config", config.path, "serve"]
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        self.process = process
        let deadline = Date().addingTimeInterval(readinessTimeout)
        while Date() < deadline {
            let text = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            if text.contains("listening on") { return }
            if !process.isRunning {
                stop()
                throw E2EFailure("hub exited at start: \(text)")
            }
            usleep(50_000)
        }
        stop()
        throw E2EFailure("hub did not report listening within \(Int(readinessTimeout)) s")
    }

    func stop() {
        guard let process else { return }
        // `waitUntilExit` can stall inside Swift concurrency; reap with waitpid instead (ECHILD means
        // Foundation already reaped it).
        let pid = process.processIdentifier
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(20)
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            if Date() > deadline { kill(pid, SIGKILL) }
            usleep(20_000)
        }
        self.process = nil
    }

    /// Stops the hub and moves its certificate and key aside, as if they were lost.
    func takeCertificateAway() throws {
        stop()
        let files = FileManager.default
        try? files.removeItem(at: saved)
        try files.createDirectory(at: saved, withIntermediateDirectories: true)
        for file in [certificate, key] {
            try files.moveItem(at: file, to: saved.appendingPathComponent(file.lastPathComponent))
        }
    }

    /// Starts the hub while its certificate is away and a phone is paired. It must exit, name the missing file and
    /// both ways out, and make no new certificate, which would lock the phone out.
    func expectStartRefusedWithoutCertificate() throws {
        var refusal: String?
        do { try start() } catch let failure as E2EFailure { refusal = failure.description }
        guard let refusal else {
            stop()
            throw E2EFailure("the hub started without its certificate while a phone is paired")
        }
        for part in ["hub exited at start", "\(certificate.path) is missing",
                     "Put \(certificate.lastPathComponent) and \(key.lastPathComponent) back",
                     "trackex-hub new-identity --yes"] {
            try expect(refusal.contains(part), "the refusal lacks '\(part)': \(refusal)")
        }
        for file in [certificate, key] {
            try expect(!FileManager.default.fileExists(atPath: file.path),
                       "the refused start made a new \(file.lastPathComponent)")
        }
    }

    /// Starts the hub under a new certificate, made as its owner would when the paired one is gone for good.
    func startWithNewIdentity() throws {
        try run(binary.path, ["--config", config.path, "new-identity", "--yes"])
        try start()
    }

    /// Puts back the certificate and key that `takeCertificateAway()` moved, and starts the hub.
    func restoreCertificate() throws {
        stop()
        let files = FileManager.default
        for file in [certificate, key] {
            if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
            try files.moveItem(at: saved.appendingPathComponent(file.lastPathComponent), to: file)
        }
        try start()
    }

    func invite() throws -> HubInvitation {
        let text = try run(binary.path, ["--config", config.path, "invite"])
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let url = (object["hub_url"] as? String).flatMap(URL.init(string:)),
              let pin = object["tls_pin"] as? String, let code = object["code"] as? String else {
            throw E2EFailure("unexpected invite output")
        }
        return HubInvitation(hubURL: url, tlsPin: pin, code: code, expiresAt: Date().addingTimeInterval(600))
    }

    /// Points in the hub database, read directly from SQLite.
    func storedPoints() throws -> Int {
        Int(try sqlite(database, "SELECT COUNT(*) FROM points").first?.first ?? "") ?? -1
    }
}
