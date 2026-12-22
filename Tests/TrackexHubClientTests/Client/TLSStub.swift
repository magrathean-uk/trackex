import Foundation
import Network
import Security
@testable import TrackexHubClient

/// A throwaway self-signed certificate for 127.0.0.1, made with the system `openssl` at test time so no key is
/// ever committed. `pin` is the lowercase hex SHA-256 of the DER, the form of an invitation's `tls_pin`.
/// Unchecked: `SecIdentity` is an immutable CF object, safe to share across threads.
struct StubCertificate: @unchecked Sendable {
    let identity: SecIdentity
    let pin: String

    enum Failure: Error { case openssl(String), importFailed(OSStatus), noIdentity }

    static func make(name: String) throws -> StubCertificate {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = dir.appendingPathComponent("key.pem").path
        let cert = dir.appendingPathComponent("cert.pem").path
        let bundle = dir.appendingPathComponent("identity.p12").path
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                     "-keyout", key, "-out", cert, "-days", "30", "-subj", "/CN=\(name)",
                     "-addext", "subjectAltName=IP:127.0.0.1", "-addext", "extendedKeyUsage=serverAuth"])
        try openssl(["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", bundle, "-passout", "pass:stub"])
        let options: [String: Any] = [kSecImportExportPassphrase as String: "stub", kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: URL(fileURLWithPath: bundle)) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else { throw Failure.importFailed(status) }
        guard let first = (items as? [[String: Any]])?.first, let value = first[kSecImportItemIdentity as String] else {
            throw Failure.noIdentity
        }
        // swiftlint:disable:next force_cast
        let identity = value as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { throw Failure.noIdentity }
        return StubCertificate(identity: identity, pin: HubTransport.fingerprint(certificate))
    }

    private static func openssl(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.openssl(String(bytes: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        }
    }

    /// Made once per test process; each costs two openssl runs.
    static let hub = Result { try make(name: "trackex-stub-hub") }
    static let other = Result { try make(name: "trackex-stub-other") }
}

struct StubRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data

    var path: String { String(target.prefix { $0 != "?" }) }
    var query: String? { target.firstIndex(of: "?").map { String(target[target.index(after: $0)...]) } }
    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

struct StubResponse: Sendable {
    /// Where the stub closes the connection instead of finishing the reply.
    enum Cut: Sendable { case beforeHead, inBody }

    var status: Int
    var body: Data
    var headers: [String: String] = [:]
    var cut: Cut?
    /// False leaves out `Content-Length`: the body then ends where the connection closes, so a client cannot
    /// refuse it from the announced length and can only stop it as it reads.
    var announcesLength = true

    /// Closes the connection without sending anything back.
    static let dropped = StubResponse(status: 0, body: Data(), cut: .beforeHead)

    /// The reply's head, then part of its body, then the connection closes.
    func cutInBody() -> StubResponse {
        var copy = self
        copy.cut = .inBody
        return copy
    }

    static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> StubResponse {
        var all = headers
        all["Content-Type"] = "application/json"
        return StubResponse(status: status, body: Data(text.utf8), headers: all)
    }

    /// A fixture file as the body; a missing file gives an empty body, which every decoder refuses.
    static func file(_ status: Int, _ url: URL, headers: [String: String] = [:]) -> StubResponse {
        var all = headers
        all["Content-Type"] = "application/json"
        return StubResponse(status: status, body: (try? Data(contentsOf: url)) ?? Data(), headers: all)
    }
}

/// A minimal HTTPS/1.1 server on 127.0.0.1 with a chosen certificate. Records every request that got past the
/// TLS handshake; one request per connection, or several in turn with `keepAlive`.
final class TLSStub: @unchecked Sendable {
    typealias Responder = @Sendable (StubRequest) -> StubResponse

    private let listener: NWListener
    private let queue = DispatchQueue(label: "trackex.tls-stub")
    private let lock = NSLock()
    private var recorded: [StubRequest] = []
    private var responder: Responder
    private let keepAlive: Bool
    private var accepted = 0

    private(set) var port: UInt16 = 0
    /// TLS connections accepted so far.
    var connections: Int { lock.withLock { accepted } }
    var url: URL { URL(string: "https://127.0.0.1:\(port)")! }
    var requests: [StubRequest] { lock.withLock { recorded } }

    init(certificate: StubCertificate, keepAlive: Bool = false, responder: @escaping Responder) async throws {
        self.keepAlive = keepAlive
        let tls = NWProtocolTLS.Options()
        guard let identity = sec_identity_create(certificate.identity) else { throw StubCertificate.Failure.noIdentity }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.responder = responder
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        port = try await start()
    }

    func respond(with responder: @escaping Responder) {
        lock.withLock { self.responder = responder }
    }

    func stop() { listener.cancel() }

    deinit { listener.cancel() }

    private func start() async throws -> UInt16 {
        let once = OnceFlag()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case let .failed(error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { accepted += 1 }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.reply(to: request, on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func reply(to request: StubRequest, on connection: NWConnection) {
        let responder = lock.withLock {
            recorded.append(request)
            return self.responder
        }
        let response = responder(request)
        if response.cut == .beforeHead {
            connection.forceCancel()
            return
        }
        let persistence = keepAlive ? "keep-alive" : "close"
        // A cut reply is chunked and stops inside its only chunk, so the client cannot take the close as its end.
        let framing = (response.cut == .inBody ? "Transfer-Encoding: chunked" : "Content-Length: \(response.body.count)") + "\r\n"
        var head = "HTTP/1.1 \(response.status) Stub\r\n" + (response.announcesLength || response.cut != nil ? framing : "")
            + "Connection: \(persistence)\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        var bytes = Data((head + "\r\n").utf8)
        if response.cut == .inBody {
            bytes.append(Data((String(response.body.count, radix: 16) + "\r\n").utf8))
            bytes.append(response.body.prefix(response.body.count / 2))
        } else {
            bytes.append(response.body)
        }
        let keepAlive = keepAlive && response.cut == nil
        let cut = response.cut != nil
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            if keepAlive, error == nil, let self {
                self.receive(connection, buffer: Data())
            } else if cut {
                connection.forceCancel()
            } else {
                connection.cancel()
            }
        })
    }

    /// A complete request (head plus `Content-Length` body) or nil while more bytes are needed.
    static func parse(_ buffer: Data) -> StubRequest? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = (String(bytes: buffer[..<end.lowerBound], encoding: .utf8) ?? "").components(separatedBy: "\r\n")
        let start = lines.first?.split(separator: " ") ?? []
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        return StubRequest(method: String(start[0]), target: String(start[1]), headers: headers, body: Data(body.prefix(length)))
    }
}

/// Resumes a continuation exactly once from callbacks that may fire repeatedly.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}
