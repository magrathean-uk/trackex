import Foundation
import Security
import TrackexCore

/// What a finished background upload means for its batch.
enum BackgroundUploadOutcome: Sendable, Equatable {
    /// The hub replied exactly `{"result":"ok"}` over a pinned connection.
    case acknowledged
    /// A 4xx other than 401, 408, 425 and 429: the hub refused the batch, so it is quarantined.
    case rejected(code: String)
    /// A 2xx on a connection whose pin this process could not vouch for: the reply is not trusted,
    /// but nothing is wrong with the hub, so the batch is sent again at once instead of backing off.
    case unverified
    /// No reply, a 5xx, a 401, a 408, 425 or 429, a reply that fails its schema, or any other reply
    /// on a connection whose pin was not verified.
    case failed
}

/// The hub endpoint and certificate pin a server-trust challenge matched.
private struct PinnedEndpoint: Equatable {
    let host: String
    let port: Int
    let pin: String

    init?(_ credential: HubDeviceCredential) {
        guard let host = credential.hubURL.host()?.lowercased() else { return nil }
        self.host = host
        port = credential.hubURL.port ?? 443
        pin = credential.tlsPin
    }
}

/// Uploads outbox batches through a background `URLSession` (interface 2), so a batch handed over
/// before the app is suspended still reaches the hub, and the system relaunches the app to report
/// it.
///
/// Each upload sends the Overland body from a file (background sessions upload only from files) to
/// the paired hub with the bearer from the `SecureItemStore`. The leaf certificate is compared with
/// the pairing's `tls_pin` on every connection, as `HubTransport` does, and redirects are refused.
/// The session is flushed before each upload, but the system may still carry a task over a
/// connection it already trusted, without a new challenge. A reply therefore counts as pinned when
/// that task's own challenge matched the pin, or when the task was created by this process and this
/// process already matched the current stored host, port and pin in an earlier challenge (no
/// challenge has failed since). Any other reply is not trusted. A 401 marks the pairing as needing
/// a re-pair.
///
/// `StoreOutbox` drives it: it hands over the head batch, waits while the task runs and settles the
/// batch when the task completes. The app passes `handleEventsForBackgroundURLSession` to
/// `StoreOutbox.handleBackgroundSessionEvents(identifier:completionHandler:)`.
public final class BackgroundBatchUploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public static let defaultIdentifier = "com.magrathean.trackex.outbox"

    public let identifier: String
    private let diagnostics: TransferDiagnostics
    private let configuration: URLSessionConfiguration
    private let credentials: HubCredentialStore
    private let directory: URL
    private let lock = NSLock()
    private var session: URLSession?
    private var received: [Int: Data] = [:]
    private var verified: Set<Int> = []
    /// Tasks this process created; a task carried over from an earlier process is not among them.
    private var createdHere: Set<Int> = []
    /// What the last successful challenge in this process matched; nil after any failed challenge.
    private var sessionPin: PinnedEndpoint?
    private let now: @Sendable () -> Date
    private var finish: (@Sendable (Int64, BackgroundUploadOutcome) async -> Void)?
    private var systemCompletion: (@Sendable () -> Void)?
    private var settling = 0
    /// Batches whose task completed and whose outcome the outbox is still settling.
    private var completing: [Int64: Int] = [:]
    private var eventsDelivered = false

    /// - Parameter directory: where the request bodies wait for the system; in the app's container.
    public convenience init(identifier: String = BackgroundBatchUploader.defaultIdentifier,
                            secureStore: any SecureItemStore = KeychainStore(), directory: URL,
                            diagnostics: (any DiagnosticsLog)? = nil) {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        #if os(iOS) || os(watchOS)
        configuration.sessionSendsLaunchEvents = true
        #endif
        self.init(identifier: identifier, configuration: configuration, secureStore: secureStore, directory: directory,
                  diagnostics: diagnostics)
    }

    /// Tests pass a foreground configuration and their own clock; the delegate path is the same.
    init(identifier: String, configuration: URLSessionConfiguration, secureStore: any SecureItemStore, directory: URL,
         diagnostics: (any DiagnosticsLog)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        self.diagnostics = TransferDiagnostics(log: diagnostics)
        self.identifier = identifier
        self.configuration = configuration
        self.credentials = HubCredentialStore(secureStore: secureStore)
        self.directory = directory
        self.now = now
    }

    // MARK: Used by StoreOutbox

    /// Installs the completion handler and opens the session, which reconnects to the tasks of an
    /// earlier launch and delivers their outstanding events. Request bodies no task uses any more are
    /// removed.
    func attach(_ finish: @escaping @Sendable (Int64, BackgroundUploadOutcome) async -> Void) async {
        lock.withLock { self.finish = finish }
        let tasks = await openSession().allTasks
        let live = Set(tasks.compactMap { Self.parse($0.taskDescription)?.file })
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("batch-") && !live.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// True while a task for this batch is running or waiting in the session, or its completion is
    /// still being settled.
    func isUploading(_ operation: Int64) async -> Bool {
        if lock.withLock({ completing[operation] != nil }) { return true }
        return await openSession().allTasks.contains { task in
            Self.parse(task.taskDescription)?.operation == operation && task.state != .completed && task.state != .canceling
        }
    }

    /// Seconds since the newest live task for this batch was created; nil when there is none or its
    /// completion is still being settled.
    func runningUploadAge(_ operation: Int64) async -> TimeInterval? {
        if lock.withLock({ completing[operation] != nil }) { return nil }
        let starts = await openSession().allTasks.compactMap { task -> Date? in
            guard let parsed = Self.parse(task.taskDescription), parsed.operation == operation,
                  task.state != .completed, task.state != .canceling else { return nil }
            return parsed.started
        }
        guard let newest = starts.max() else { return nil }
        return now().timeIntervalSince(newest)
    }

    /// Cancels every task for this batch. Its completion arrives as a failure, which the outbox
    /// ignores once the batch is no longer in flight.
    func cancelUploads(_ operation: Int64) async {
        for task in await openSession().allTasks where Self.parse(task.taskDescription)?.operation == operation {
            task.cancel()
        }
    }

    /// Writes the batch's body to a file and starts its upload task. Throws `HubError.notPaired` or
    /// `HubError.unauthorized` without uploading when there is no usable pairing, and
    /// `HubError.rejected` when the points cannot be encoded (as `HubClient.ingest` does).
    func upload(_ operation: Int64, points: [Point], deviceID: String) async throws {
        guard let stored = try credentials.load() else { throw HubError.notPaired }
        guard !stored.rePairRequired else { throw HubError.unauthorized }
        let body: Data
        do {
            body = try OverlandCodec.encode(points, deviceID: deviceID)
        } catch OverlandCodecError.tooManyFeatures(let count) {
            throw HubError.rejected(status: 400, code: "too_many_features", message: "\(count) features")
        } catch {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "\(error)")
        }
        guard var request = HubRequest(method: "POST", path: "/v1/ingest/overland").urlRequest(base: stored.hubURL),
              request.url?.scheme == "https" else { throw HubError.pinMismatch }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpShouldHandleCookies = false
        request = stored.authorising(request)

        let name = "batch-\(operation)-\(UUID().uuidString).json"
        let file = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try body.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let session = await openSession()
        // Asks for a new connection per upload; the system may still reuse one (see the type's notes).
        await session.flush()
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = "\(operation)|\(name)|\(now().timeIntervalSince1970)"
        lock.withLock { _ = createdHere.insert(task.taskIdentifier) }
        diagnostics.record("upload_task_created", operation: operation, fields: [
            "session": .string(configuration.identifier == nil ? "foreground" : "background")
        ])
        task.resume()
    }

    /// Keeps the system's completion handler until the session finished delivering its events.
    func holdSystemCompletion(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock {
            systemCompletion = handler
            eventsDelivered = false
        }
    }

    private func openSession() async -> URLSession {
        lock.withLock {
            if let session { return session }
            let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            session = created
            return created
        }
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { received[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (body, challenged, createdHere, sessionPin, finish) = lock.withLock {
            (received.removeValue(forKey: task.taskIdentifier) ?? Data(),
             verified.remove(task.taskIdentifier) != nil, self.createdHere.remove(task.taskIdentifier) != nil,
             self.sessionPin, self.finish)
        }
        guard let parsed = Self.parse(task.taskDescription) else { return }
        let operation = parsed.operation
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(parsed.file))
        let pin: PinCheck
        if challenged {
            pin = .challenge
        } else if createdHere, let sessionPin, sessionPin == (try? credentials.load()).flatMap(PinnedEndpoint.init) {
            pin = .earlierChallenge
        } else {
            pin = .notVerified
        }
        let (outcome, reason) = outcome(of: task, error: error, body: body, pin: pin)
        var fields: [String: DiagnosticsValue] = [:]
        if outcome != .acknowledged { fields = diagnostics.failure(error) }
        if let reason { fields["reason"] = .string(reason) }
        if outcome == .acknowledged, pin == .earlierChallenge { fields["pin"] = .string("earlier_challenge") }
        if let http = task.response as? HTTPURLResponse { fields["http_status"] = .int(http.statusCode) }
        if let started = parsed.started {
            fields["duration"] = .double(max(0, now().timeIntervalSince(started)))
        }
        diagnostics.record("task_completed", operation: operation, fields: fields)
        guard let finish else { return }
        lock.withLock {
            settling += 1
            completing[operation, default: 0] += 1
        }
        Task {
            await finish(operation, outcome)
            self.settled(operation)
        }
    }

    /// The system's completion handler runs once the session delivered every event and every batch
    /// it reported is settled in the store, so the app is not suspended halfway through.
    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.withLock { eventsDelivered = true }
        settled(nil)
    }

    private func settled(_ operation: Int64?) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            if let operation {
                settling -= 1
                completing[operation, default: 1] -= 1
                if completing[operation] == 0 { completing[operation] = nil }
            }
            guard settling == 0, eventsDelivered, let handler = systemCompletion else { return nil }
            systemCompletion = nil
            eventsDelivered = false
            return handler
        }
        if let handler { DispatchQueue.main.async { handler() } }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let stored = try? credentials.load(), let host = stored.hubURL.host()?.lowercased(),
              space.host.lowercased() == host, space.port == (stored.hubURL.port ?? 443),
              let trust = space.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              HubTransport.fingerprint(leaf) == stored.tlsPin else {
            lock.withLock {
                _ = verified.remove(task.taskIdentifier)
                sessionPin = nil
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        lock.withLock {
            _ = verified.insert(task.taskIdentifier)
            sessionPin = PinnedEndpoint(stored)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    // MARK: Outcome

    /// How a reply's connection was matched against the pin.
    private enum PinCheck: Equatable {
        /// This task's own server-trust challenge matched.
        case challenge
        /// No challenge for this task, but this process matched the current stored pin earlier.
        case earlierChallenge
        /// Nothing in this process vouches for the connection.
        case notVerified
    }

    /// The outcome and, for anything but an acknowledgement or a refusal, a short reason for the
    /// diagnostics line.
    private func outcome(of task: URLSessionTask, error: Error?, body: Data, pin: PinCheck)
        -> (BackgroundUploadOutcome, String?) {
        guard error == nil else { return (.failed, "transport") }
        guard let http = task.response as? HTTPURLResponse else { return (.failed, "no_response") }
        guard pin != .notVerified else {
            // Never trusted: no acknowledgement, re-pair or quarantine from an unverified connection.
            return (200..<300).contains(http.statusCode) ? (.unverified, "unpinned") : (.failed, "unpinned")
        }
        switch http.statusCode {
        case 200..<300:
            return (try? HubWire.ingestOK(body)) != nil ? (.acknowledged, nil) : (.failed, "bad_body")
        case 401:
            markRePairRequired(sentWith: task.originalRequest?.value(forHTTPHeaderField: "Authorization"))
            return (.failed, "unauthorized")
        case let status where OutboxBackoff.retryableStatuses.contains(status):
            return (.failed, "busy")
        case 400..<500:
            return (.rejected(code: (try? HubWire.errorEnvelope(body))?.code ?? "unknown"), nil)
        default:
            return (.failed, "server")
        }
    }

    /// As `HubClient` does: only the bearer that was refused; a pairing that replaced it stays valid.
    private func markRePairRequired(sentWith authorization: String?) {
        guard var current = try? credentials.load(), let authorization,
              current.authorising(URLRequest(url: current.hubURL)).value(forHTTPHeaderField: "Authorization") == authorization
        else { return }
        current.rePairRequired = true
        try? credentials.save(current)
    }

    /// A task's `operation|file|start` description, the start in seconds since 1970.
    private struct TaskTag {
        let operation: Int64
        let file: String
        let started: Date?
    }

    private static func parse(_ description: String?) -> TaskTag? {
        guard let parts = description?.split(separator: "|"), parts.count >= 2,
              let operation = Int64(parts[0]) else { return nil }
        let started = parts.count >= 3 ? Double(parts[2]).map { Date(timeIntervalSince1970: $0) } : nil
        return TaskTag(operation: operation, file: String(parts[1]), started: started)
    }
}
