import Darwin
import Foundation
import TrackexCore

/// A `trackex-hub serve` on a loopback port with its database, certificate and logs in a scratch directory.
final class ScratchHub: @unchecked Sendable {
    let binary: URL
    let directory: URL
    let port: Int
    private var process: Process?
    private var starts = 0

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
            at: directory.appendingPathComponent("data"), withIntermediateDirectories: true)
        let toml = "bind = \"127.0.0.1:\(port)\"\ndatabase = \"\(database.path)\"\n"
        try Data(toml.utf8).write(to: config)
    }

    var isRunning: Bool { process != nil }

    /// Starts the server and returns once it listens; fails if it exits or stays silent.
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
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let text = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            if text.contains("listening on") { return }
            if !process.isRunning { throw E2EFailure("hub exited at start: \(text)") }
            usleep(50_000)
        }
        throw E2EFailure("hub did not report listening within 20 s")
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

    /// Restarts the hub under a newly generated certificate, keeping the paired one aside.
    func startWithForeignCertificate() throws {
        stop()
        let files = FileManager.default
        try? files.removeItem(at: saved)
        try files.createDirectory(at: saved, withIntermediateDirectories: true)
        try files.moveItem(at: certificate, to: saved.appendingPathComponent(certificate.lastPathComponent))
        try files.moveItem(at: key, to: saved.appendingPathComponent(key.lastPathComponent))
        try start()
    }

    /// Restarts the hub under the certificate it had at pairing.
    func restoreCertificate() throws {
        stop()
        let files = FileManager.default
        try files.removeItem(at: certificate)
        try files.removeItem(at: key)
        try files.moveItem(at: saved.appendingPathComponent(certificate.lastPathComponent), to: certificate)
        try files.moveItem(at: saved.appendingPathComponent(key.lastPathComponent), to: key)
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
