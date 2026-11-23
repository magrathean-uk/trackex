import Foundation
import Security
import TrackexCore

/// Uploads outbox batches through a background `URLSession` (interface 2), so a batch handed over
/// before the app is suspended still reaches the hub, and the system relaunches the app to report
/// it.
///
/// Each upload sends the Overland body from a file (background sessions upload only from files) to
/// the paired hub with the bearer from the `SecureItemStore`. The leaf certificate is compared with
/// the pairing's `tls_pin` on every connection, as `HubTransport` does, and redirects are refused.
/// The session is flushed before each upload, but the system may still carry a task over a
/// connection it already trusted, without a new challenge. A reply therefore counts as pinned only
/// when that task's own challenge matched, and the stored pairing at completion (host, port, pin and
/// bearer) is still the one the challenge matched and the task's request was made for, and the task's
/// final request URL is the one it was made for (a redirect makes it unverified). No other task or
/// earlier challenge vouches for it. Any other reply is not trusted: a 2xx is `.unverified`
/// and the outbox sends the batch itself. A trusted 401 marks that pairing as needing a re-pair.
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
    /// What each task's own server-trust challenge matched; removed when a challenge fails.
    private var verified: [Int: PinnedPairing] = [:]
    private let now: @Sendable () -> Date
    private var finish: (@Sendable (Int64, BackgroundUploadOutcome) async -> Void)?
    private var afterPrepare: (@Sendable (Int64) async -> Void)?
    private var systemCompletion: (@Sendable () -> Void)?
    private var settling = 0
    /// Batches whose task completed and whose outcome the outbox is still settling.
    private var completing: [Int64: Int] = [:]
    /// Set when the session reported its events finished; kept until a system completion handler
    /// consumes it, whichever of the two arrives first.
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
    /// still being settled. A completion that arrives while the session is asked counts too.
    func isUploading(_ operation: Int64) async -> Bool {
        if isCompleting(operation) { return true }
        let running = await openSession().allTasks.contains { task in
            Self.parse(task.taskDescription)?.operation == operation && task.state != .completed && task.state != .canceling
        }
        return running || isCompleting(operation)
    }

    private func isCompleting(_ operation: Int64) -> Bool {
        lock.withLock { completing[operation] != nil }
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
    func upload(_ operation: Int64, points: [Point], identity: UploadIdentity) async throws {
        let prepared = try await prepare(operation)
        try start(prepared, operation: operation, points: points, identity: identity)
    }

    /// Keeps the system's completion handler until the session finished delivering its events. A
    /// finish the session reported before the handler arrived is kept for it, so it runs once every
    /// reported batch is settled.
    func holdSystemCompletion(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { systemCompletion = handler }
        settled(nil)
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
        let parsed = Self.parse(task.taskDescription)
        // Reserved before anything else, so the outbox never sees the batch without a task meanwhile.
        let (body, challenged, finish) = lock.withLock {
            if let parsed, finish != nil {
                settling += 1
                completing[parsed.operation, default: 0] += 1
            }
            return (received.removeValue(forKey: task.taskIdentifier) ?? Data(), verified.removeValue(forKey: task.taskIdentifier),
                    self.finish)
        }
        guard let parsed else { return }
        let operation = parsed.operation
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(parsed.file))
        let current = (try? credentials.load()).flatMap(PinnedPairing.init)
        let pinned = challenged != nil && challenged == current && challenged?.matches(task.originalRequest) == true
            && Self.reachedOriginalURL(original: task.originalRequest?.url, final: task.currentRequest?.url ?? task.response?.url)
        let (outcome, reason) = outcome(of: task, error: error, body: body, pinned: pinned)
        var fields: [String: DiagnosticsValue] = [:]
        if outcome != .acknowledged { fields = diagnostics.failure(error) }
        if let reason { fields["reason"] = .string(reason) }
        if let http = task.response as? HTTPURLResponse { fields["http_status"] = .int(http.statusCode) }
        if let started = parsed.started {
            fields["duration"] = .double(max(0, now().timeIntervalSince(started)))
        }
        diagnostics.record("task_completed", operation: operation, fields: fields)
        guard let finish else { return }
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
        // The challenge must be for the stored pairing's host and port, the task's request must carry
        // that pairing's bearer to that host, and the leaf certificate must match its pin.
        guard let stored = try? credentials.load(), let pairing = PinnedPairing(stored),
              space.host.lowercased() == pairing.host, space.port == pairing.port,
              pairing.matches(task.originalRequest),
              let trust = space.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              HubTransport.fingerprint(leaf) == pairing.pin else {
            lock.withLock { _ = verified.removeValue(forKey: task.taskIdentifier) }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        lock.withLock { verified[task.taskIdentifier] = pairing }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// True when the task's final request went to the URL it was made for. A background session follows a
    /// redirect without asking the delegate, over a connection that may bring no new challenge, so a
    /// redirected task's earlier proof does not vouch for its reply.
    static func reachedOriginalURL(original: URL?, final: URL?) -> Bool {
        guard let original, let final else { return false }
        return original == final
    }

    // MARK: Outcome

    /// The outcome and, for anything but an acknowledgement or a refusal, a short reason for the
    /// diagnostics line. `pinned` is the task's own proof (see the type's notes).
    private func outcome(of task: URLSessionTask, error: Error?, body: Data, pinned: Bool)
        -> (BackgroundUploadOutcome, String?) {
        guard let http = task.response as? HTTPURLResponse else { return (.lost, error == nil ? "no_response" : "transport") }
        // The connection failed after the headers: a refusal-class status is counted like a complete one
        // without pin proof (its body cannot be trusted), anything else backs off.
        guard error == nil else {
            let outcome = Self.unpinnedOutcome(status: http.statusCode)
            return outcome == .unverifiedRefusal ? (outcome, "transport_after_refusal") : (.failed, "transport")
        }
        guard pinned else {
            return (Self.unpinnedOutcome(status: http.statusCode), "unpinned")
        }
        switch http.statusCode {
        case 200..<300:
            return (try? HubWire.ingestOK(body)) != nil ? (.acknowledged, nil) : (.failed, "bad_body")
        case 401:
            if markRePairRequired(sentWith: task.originalRequest?.value(forHTTPHeaderField: "Authorization")) {
                diagnostics.log?.record(DiagnosticsEvent(kind: .session, fields: [
                    "event": .string("re_pair_required"), "endpoint": .string("ingest"), "status": .int(401)
                ]))
            }
            return (.failed, "unauthorized")
        case let status where OutboxBackoff.retryableStatuses.contains(status):
            return (.failed, "busy")
        case 400..<500:
            return (.rejected(code: (try? HubWire.errorEnvelope(body))?.code ?? "unknown"), nil)
        default:
            return (.failed, "server")
        }
    }

    /// As `HubClient` does: only the bearer that was refused; a pairing that replaced it stays valid,
    /// also when it is written between this read and the write.
    /// True when the flag was written by this call (once per transition).
    private func markRePairRequired(sentWith authorization: String?) -> Bool {
        guard let current = try? credentials.load(), let authorization, !current.rePairRequired,
              current.authorising(URLRequest(url: current.hubURL)).value(forHTTPHeaderField: "Authorization") == authorization
        else { return false }
        return (try? credentials.update(ifStill: current) { stored in
            var stored = stored
            stored.rePairRequired = true
            return stored
        }) ?? false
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

extension BackgroundBatchUploader {
    /// A reply without the task's own pin proof is never trusted: no acknowledgement, re-pair or
    /// quarantine comes from it by itself. A 2xx is sent again in process; a refusal-class 4xx is counted.
    static func unpinnedOutcome(status: Int) -> BackgroundUploadOutcome {
        switch status {
        case 200..<300:
            return .unverified
        case 400..<500 where status != 401 && !OutboxBackoff.retryableStatuses.contains(status):
            return .unverifiedRefusal
        default:
            return .failed
        }
    }

    /// The exact body the newest live task for this batch submitted; nil when there is no live task or
    /// its body file cannot be read.
    func submittedBody(_ operation: Int64) async -> Data? {
        let newest = await openSession().allTasks.compactMap { task -> TaskTag? in
            guard let parsed = Self.parse(task.taskDescription), parsed.operation == operation,
                  task.state != .completed, task.state != .canceling else { return nil }
            return parsed
        }.max { ($0.started ?? .distantPast) < ($1.started ?? .distantPast) }
        guard let newest else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent(newest.file))
    }
}

/// Upload preparation (DEC-060): everything that waits happens in `prepare`; `start` runs without suspending.
extension BackgroundBatchUploader {
    /// The request and session of one upload, ready for `start`.
    struct PreparedUpload: @unchecked Sendable {
        fileprivate let request: URLRequest
        fileprivate let session: URLSession
    }

    /// Everything of an upload that waits: the pairing, the request and a flushed session. The points are
    /// handed to `start` only afterwards, so the caller reads them after the last suspension (DEC-060).
    func prepare(_ operation: Int64) async throws -> PreparedUpload {
        guard let stored = try credentials.load() else { throw HubError.notPaired }
        guard !stored.rePairRequired else { throw HubError.unauthorized }
        guard var request = HubRequest(method: "POST", path: "/v1/ingest/overland").urlRequest(base: stored.hubURL),
              request.url?.scheme == "https" else { throw HubError.pinMismatch }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpShouldHandleCookies = false
        request = stored.authorising(request)
        let session = await openSession()
        // Asks for a new connection per upload; the system may still reuse one (see the type's notes).
        await session.flush()
        if let hook = lock.withLock({ afterPrepare }) { await hook(operation) }
        return PreparedUpload(request: request, session: session)
    }

    /// Encodes `points`, writes the body file and starts the upload task, without suspending, so the
    /// caller can run it while it holds the store's write lock over the batch's current points.
    func start(_ prepared: PreparedUpload, operation: Int64, points: [Point], identity: UploadIdentity) throws {
        let body: Data
        do {
            body = try OverlandCodec.encodeUpload(points, identity: identity)
        } catch OverlandCodecError.tooManyFeatures(let count) {
            throw HubError.rejected(status: 400, code: "too_many_features", message: "\(count) features")
        } catch {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "\(error)")
        }
        let name = "batch-\(operation)-\(UUID().uuidString).json"
        let file = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try body.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let task = prepared.session.uploadTask(with: prepared.request, fromFile: file)
        task.taskDescription = "\(operation)|\(name)|\(now().timeIntervalSince1970)"
        diagnostics.record("upload_task_created", operation: operation, fields: [
            "session": .string(configuration.identifier == nil ? "foreground" : "background")
        ])
        task.resume()
    }

    /// Tests only: runs after `prepare` has done all its waiting, before it returns.
    func setAfterPrepare(_ hook: (@Sendable (Int64) async -> Void)?) {
        lock.withLock { afterPrepare = hook }
    }
}
