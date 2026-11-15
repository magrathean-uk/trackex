import Foundation
import TrackexCore
import TrackexWatchSync
import WatchConnectivity

/// The WatchConnectivity side of the phone: hands each `transferUserInfo` batch and the watch's application
/// context to `PhoneWatchReceiver` (which queues them until it runs, so a transfer that made iOS launch the
/// app is kept; one that arrives before `attach` is held here and handed over on attach), publishes the
/// phone's context, and keeps the watch's exported log files (`didReceive file`) in `watchLogDirectory` for
/// the share sheet.
private final class ProbeReply: @unchecked Sendable {
    let send: ([String: Any]) -> Void
    init(_ send: @escaping ([String: Any]) -> Void) { self.send = send }
}

final class WatchConnectivityLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    private let watchLogDirectory: URL
    private let lock = NSLock()
    private var receiver: PhoneWatchReceiver?
    private var published: [Date: Data] = [:]
    private var early: [WatchInbound] = []
    private let logRequests = PilotLogRequests()
    private var pendingLogRequests: [String] = []
    /// Called once the session is activated: a context can only be sent from then on.
    private var onActivated: (@Sendable () -> Void)?

    init(watchLogDirectory: URL) {
        self.watchLogDirectory = watchLogDirectory
        super.init()
    }

    func attach(_ receiver: PhoneWatchReceiver) {
        let held = lock.withLock {
            self.receiver = receiver
            defer { early = [] }
            return early
        }
        held.forEach(receiver.deliver)
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    func setOnActivated(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onActivated = handler }
    }

    /// Publishes the whole phone context as the application context.
    func send(_ context: PhoneContext) throws {
        let body = try WatchPayloadCodec.encode(context)
        try WCSession.default.updateApplicationContext(WatchPayloadCodec.envelope(body))
        lock.withLock {
            if published.count >= 20 { published.removeAll() }
            published[context.heartbeatAt] = body
        }
    }

    func requestLogs() async throws -> URL {
        try await logRequests.request { id in
            guard WCSession.isSupported() else { throw PilotLogRequests.Failure.unavailable }
            let session = WCSession.default
            self.lock.withLock {
                if session.activationState == .activated {
                    session.transferUserInfo([PilotLogMessage.requestKey: id])
                } else {
                    self.pendingLogRequests.append(id)
                }
            }
        }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        guard state == .activated else { return }
        let handler = lock.withLock {
            for id in pendingLogRequests { session.transferUserInfo([PilotLogMessage.requestKey: id]) }
            pendingLogRequests = []
            return onActivated
        }
        handler?()
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(
        _ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard message["presence_probe"] as? Bool == true else { replyHandler(["error": "unknown_request"]); return }
        guard let receiver = lock.withLock({ receiver }) else { replyHandler(["error": "receiver_unavailable"]); return }
        let reply = ProbeReply(replyHandler)
        Task { @MainActor in
            AppModel.shared.environment.diagnostics.record(DiagnosticsEvent(kind: .wake, fields: ["trigger": .string("watch_probe")]))
            do {
                let context = try await receiver.launch(zones: nil)
                guard let body = self.lock.withLock({ self.published.removeValue(forKey: context.heartbeatAt) }) else {
                    reply.send(["error": "context_unavailable"])
                    return
                }
                reply.send(WatchPayloadCodec.envelope(body))
            } catch {
                reply.send(["error": "publish_failed"])
            }
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let body = try? WatchPayloadCodec.body(of: userInfo) else { return }
        hand(.batch(body))
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let body = try? WatchPayloadCodec.body(of: applicationContext) else { return }
        hand(.watchContext(body))
    }

    private func hand(_ inbound: WatchInbound) {
        let target = lock.withLock {
            if receiver == nil { early.append(inbound) }
            return receiver
        }
        target?.deliver(inbound)
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let manager = FileManager.default
        let id = file.metadata?[PilotLogMessage.requestKey] as? String
        // Keep a unique copy of each export, even when the build and commit have not changed.
        let name = "\(UUID().uuidString)-\(file.fileURL.lastPathComponent)"
        let target = watchLogDirectory.appendingPathComponent(name)
        let result: Result<URL, any Error>
        do {
            try manager.createDirectory(at: watchLogDirectory, withIntermediateDirectories: true)
            try manager.moveItem(at: file.fileURL, to: target)
            result = .success(target)
        } catch {
            result = .failure(error)
        }
        if let id { Task { await logRequests.complete(id: id, result: result) } }
    }
}
