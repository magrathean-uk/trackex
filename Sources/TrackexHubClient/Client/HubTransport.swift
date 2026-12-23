// Source: teslatlas-service (app/Teslatlas/Networking/Hub/HubTransport.swift), AGPL-3.0-only, lifted: one
// ephemeral session per request so no pooled connection skips the pin check, pin compared on the server-trust
// challenge before any HTTP byte is sent, redirects refused.
// Copied on 12 November 2026, when the donor file stood at commit a5cf74acb of magrathean-uk/tesatlas.
import CryptoKit
import Foundation
import os
import Security
import TrackexCore

struct HubTransportResponse: Sendable {
    let status: Int
    let body: Data
    let etag: String?
    /// True when `Cache-Control` says `no-store`: the reply must not be kept as final.
    var noStore = false
    var recoveryIdentity: String?
    var recoveryGeneration: String?
    var historyRevision: String?
    var storeMark: String?
    var managedMutation: ManagedMutationReply?
}

/// HTTPS to one hub, pinned to the SHA-256 of the leaf certificate DER (interface 6).
struct HubTransport: Sendable {
    let tlsPin: String
    let requestTimeout: TimeInterval
    var requests: HubRequests?

    /// Sends `request` only over a connection whose leaf certificate matches `tlsPin`.
    /// Throws `HubError.pinMismatch` (nothing was sent), `HubError.unreachable` or `CancellationError`; the
    /// URL error behind `.unreachable` goes to `HubFailureCause.current`, if bound. With
    /// `maxBodyBytes` the body is read as it arrives and a longer one (by `Content-Length` or as read) is
    /// abandoned with `HubError.malformedReply`, so no more than that is ever buffered.
    func send(_ request: URLRequest, maxBodyBytes: Int? = nil) async throws -> HubTransportResponse {
        guard let url = request.url, url.scheme == "https", let host = url.host(), HubWire.isPin(tlsPin) else {
            throw HubError.pinMismatch
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout * 4
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        // The read that made this request, if any, hears when its own connection is verified.
        let reach = HubReach.current
        let delegate = PinnedSessionDelegate(
            tlsPin: tlsPin, host: host, port: url.port ?? 443, onVerified: { reach?.markReached() })
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer {
            requests?.remove(session)
            session.invalidateAndCancel()
        }
        try requests?.add(session)
        var request = request
        request.timeoutInterval = requestTimeout
        request.httpShouldHandleCookies = false
        do {
            let (data, response) = try await body(of: request, in: session, limit: maxBodyBytes)
            guard delegate.pinVerified, let http = response as? HTTPURLResponse else { throw HubError.pinMismatch }
            let cacheControl = http.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
            return HubTransportResponse(
                status: http.statusCode, body: data, etag: http.value(forHTTPHeaderField: "ETag"),
                noStore: cacheControl.contains("no-store"),
                recoveryIdentity: http.value(forHTTPHeaderField: "Trackex-Recovery-Id"),
                recoveryGeneration: http.value(forHTTPHeaderField: "Trackex-Restore-Generation"),
                historyRevision: http.value(forHTTPHeaderField: "Trackex-History-Revision"),
                storeMark: http.value(forHTTPHeaderField: "Trackex-Store-Mark"))
        } catch let error as HubError {
            throw error
        } catch {
            if delegate.pinRejected { throw HubError.pinMismatch }
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            HubFailureCause.current?.record(error)
            throw HubError.unreachable
        }
    }

    private func body(of request: URLRequest, in session: URLSession, limit: Int?) async throws -> (Data, URLResponse) {
        guard let limit else { return try await session.data(for: request) }
        let (bytes, response) = try await session.bytes(for: request)
        var collector = try BodyCollector(limit: limit, expected: response.expectedContentLength)
        for try await byte in bytes { try collector.append(byte) }
        return (collector.data, response)
    }

    /// Lowercase hex SHA-256 of a certificate's DER bytes, the form of `tls_pin`.
    static func fingerprint(_ certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The URLSessions of one hub client, cancellable as a group when that client is retired.
final class HubRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: Set<URLSession> = []
    private var stopped = false

    func add(_ session: URLSession) throws {
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            sessions.insert(session)
        }
    }

    func remove(_ session: URLSession) {
        _ = lock.withLock { sessions.remove(session) }
    }

    func stop() {
        let active = lock.withLock {
            stopped = true
            defer { sessions = [] }
            return sessions
        }
        for session in active { session.invalidateAndCancel() }
    }
}

/// Accepts the server only when its leaf certificate's SHA-256 equals the pin and the challenge is for the
/// requested host and port. The flags are written on URLSession's delegate queue and read after the task
/// finished, under the lock.
final class PinnedSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let tlsPin: String
    private let host: String
    private let port: Int
    private let lock = NSLock()
    private var verified = false
    private var rejected = false
    private let onVerified: @Sendable () -> Void

    init(tlsPin: String, host: String, port: Int, onVerified: @escaping @Sendable () -> Void = {}) {
        self.onVerified = onVerified
        self.tlsPin = tlsPin
        self.host = host.lowercased()
        self.port = port
    }

    var pinVerified: Bool { lock.withLock { verified && !rejected } }
    var pinRejected: Bool { lock.withLock { rejected } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        decide(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        decide(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Never follow a redirect: the 3xx itself is the reply.
        completionHandler(nil)
    }

    private func decide(_ challenge: URLAuthenticationChallenge,
                        _ completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            // HTTP authentication schemes: no credential is stored, so the reply's 401 reaches the caller.
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let trust = space.serverTrust, space.host.lowercased() == host, space.port == port,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              HubTransport.fingerprint(leaf) == tlsPin else {
            lock.withLock { rejected = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        lock.withLock { verified = true }
        onVerified()
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// The transport error behind the last `HubError.unreachable` of the requests made while it was bound: its
/// domain and code, and those of the error under it (the POSIX or Network error a `URLError` wraps). Only
/// these numbers are kept, never the error itself, whose user info holds the URL and host. A caller that
/// logs a failure binds one with `HubFailureCause.$current` around its request.
final class HubFailureCause: Sendable {
    @TaskLocal static var current: HubFailureCause?

    struct Detail: Sendable, Hashable {
        var domain: String
        var code: Int
        var underlyingDomain: String?
        var underlyingCode: Int?
    }

    private let detail = OSAllocatedUnfairLock<Detail?>(initialState: nil)

    var recorded: Detail? { detail.withLock { $0 } }

    func record(_ error: any Error) {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        detail.withLock {
            $0 = Detail(domain: error.domain, code: error.code, underlyingDomain: underlying?.domain,
                        underlyingCode: underlying?.code)
        }
    }

    /// The diagnostics fields: `error_domain` and `error_code` of the cause, and the one under it.
    var fields: [String: DiagnosticsValue] {
        guard let recorded else { return [:] }
        var fields: [String: DiagnosticsValue] = [
            "error_domain": .string(recorded.domain), "error_code": .int(recorded.code)
        ]
        if let domain = recorded.underlyingDomain, let code = recorded.underlyingCode {
            fields["underlying_error_domain"] = .string(domain)
            fields["underlying_error_code"] = .int(code)
        }
        return fields
    }
}

/// A reply body read up to `limit` bytes; past it (announced or read) the reply is refused.
struct BodyCollector {
    let limit: Int
    private(set) var data = Data()

    init(limit: Int, expected: Int64) throws {
        guard expected <= Int64(limit) else { throw HubError.malformedReply }
        self.limit = limit
        data.reserveCapacity(expected > 0 ? Int(expected) : 0)
    }

    mutating func append(_ byte: UInt8) throws {
        guard data.count < limit else { throw HubError.malformedReply }
        data.append(byte)
    }
}
