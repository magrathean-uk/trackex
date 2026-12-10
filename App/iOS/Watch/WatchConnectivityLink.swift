import CoreLocation
import Foundation
import TrackexCore
import TrackexWatchSync
import WatchConnectivity

/// The WatchConnectivity side of the phone: hands each `transferUserInfo` batch and presence ping (queued, or
/// as a message that woke the app), and the watch's application context, to `PhoneWatchReceiver` (which queues
/// them until it runs, so a delivery that made iOS launch the app is kept; one that arrives before `attach` is
/// held here and handed over on attach),
/// answers a presence ping with the phone's last known fix (`setPhoneFixProvider`) and the time it vouches for
/// that fix (`setPhoneStillProvider`),
/// keeps the latest watch context and the time anything last arrived from the watch for the phone's screens,
/// publishes the phone's context once the session is
/// activated, and keeps only the newest exported watch log file (`didReceive file`) in `watchLogDirectory`
/// for the share sheet.
final class WatchConnectivityLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    /// A context older than the last one sent by less than this was overtaken by a newer publish and is
    /// dropped; a larger gap is a clock correction and goes out.
    private static let reorderWindow: TimeInterval = 60
    /// A process that has not been in the foreground and started this recently was launched for the delivery.
    private static let launchWindow: TimeInterval = 30

    private let watchLogDirectory: URL
    private let watchContexts: ReceivedWatchContextStore
    private let eraseJournal = WatchEraseJournal.shared
    private let lock = NSLock()
    private var receiver: PhoneWatchReceiver?
    private var early: [WatchInbound] = []
    private var retired = false
    private let logRequests = PilotLogRequests()
    private var pendingLogRequests: [String] = []
    /// The latest context asked for before activation; it goes out when activation completes.
    private var heldContext: PhoneContext?
    private var lastSentHeartbeat: Date?
    private let createdAt = Date()
    private var active = false
    private var everActive = false
    private var observers: [any NSObjectProtocol] = []
    /// Called once the session is activated: a context can only be sent from then on.
    private var onActivated: (@Sendable () -> Void)?
    /// The phone's last recorded point, for the answer to a presence ping; nil until the app provides it.
    private var phoneFix: (@Sendable () async -> Point?)?
    /// Whether the phone's tracking engine is paused or asleep in a zone; until the app provides it, not paused.
    private var phoneStill: (@Sendable () async -> Bool)?

    /// The session is not activated, so the answer to a presence ping cannot be queued.
    struct NotActivated: Error {}

    init(watchLogDirectory: URL, watchContexts: ReceivedWatchContextStore = ReceivedWatchContextStore()) {
        self.watchLogDirectory = watchLogDirectory
        self.watchContexts = watchContexts
        super.init()
        observeAppState()
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func attach(_ receiver: PhoneWatchReceiver) {
        receiver.setAppStateProvider { [weak self] in self?.appState }
        receiver.setPresenceAnswerSender { [weak self] ping in
            guard let self else { throw NotActivated() }
            return try await self.answer(ping)
        }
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
        if session.activationState == .activated {
            self.session(session, activationDidCompleteWith: .activated, error: nil)
        } else {
            session.activate()
        }
    }

    func setOnActivated(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onActivated = handler }
    }

    /// Where the answer to a presence ping takes the phone's last known fix from.
    func setPhoneFixProvider(_ provider: @escaping @Sendable () async -> Point?) {
        lock.withLock { phoneFix = provider }
    }

    /// Whether the phone's tracking engine is paused or asleep in a zone, so it has not moved since its last fix.
    func setPhoneStillProvider(_ provider: @escaping @Sendable () async -> Bool) {
        lock.withLock { phoneStill = provider }
    }

    /// Queues the answer to `ping`: its id and the phone's last known fix, if there is one. That is the newer of
    /// the last recorded point and Core Location's own last fix, because zones drop the recorded points inside
    /// them, so at home the recorded point can lie at the zone's edge. The fix is valid now while the engine is
    /// paused or asleep in a zone (the phone has not moved since), otherwise at its own time.
    private func answer(_ ping: PresencePing) async throws -> PresenceAnswer {
        let (provider, stillProvider) = lock.withLock { (phoneFix, phoneStill) }
        let point = await provider?()
        let cached = await MainActor.run { () -> PresenceAnswer.Fix? in
            guard let location = CLLocationManager().location else { return nil }
            return PresenceAnswer.Fix(
                latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                horizontalAccuracy: location.horizontalAccuracy, timestamp: location.timestamp)
        }
        let fix = PresenceAnswer.Fix.newest(point.map { PresenceAnswer.Fix($0) }, cached)
        let still = await stillProvider?() ?? false
        let answer = PresenceAnswer(pingID: ping.id, fix: fix, validAt: still ? Date() : fix?.timestamp)
        try lock.withLock {
            guard !retired, eraseJournal.pending() == nil,
                  WCSession.isSupported(), WCSession.default.activationState == .activated else { throw NotActivated() }
            WCSession.default.transferUserInfo(answer.userInfo)
        }
        return answer
    }

    /// Publishes the whole phone context as the application context. Before activation it is held and sent
    /// when activation completes, so a launch publish never fails for want of a session.
    func send(_ context: PhoneContext) throws {
        let body = try WatchPayloadCodec.encode(context)
        try lock.withLock {
            guard !retired else { throw NotActivated() }
            guard eraseJournal.pending() == nil, WCSession.isSupported(), WCSession.default.activationState == .activated else {
                heldContext = context
                return
            }
            heldContext = nil
            try update(context, body: body)
        }
    }

    /// Sends under `lock`, so sends leave in order; a context overtaken by a newer one is dropped.
    private func update(_ context: PhoneContext, body: Data) throws {
        if let last = lastSentHeartbeat, context.heartbeatAt < last,
           last.timeIntervalSince(context.heartbeatAt) < Self.reorderWindow {
            return
        }
        try WCSession.default.updateApplicationContext(WatchPayloadCodec.envelope(body))
        lastSentHeartbeat = context.heartbeatAt
    }

    func requestLogs() async throws -> URL {
        try await logRequests.request { id in
            guard WCSession.isSupported() else { throw PilotLogRequests.Failure.unavailable }
            let session = WCSession.default
            try self.lock.withLock {
                guard !self.retired, self.eraseJournal.pending() == nil else { throw PilotLogRequests.Failure.unavailable }
                if session.activationState == .activated {
                    session.transferUserInfo([PilotLogMessage.requestKey: id])
                } else {
                    self.pendingLogRequests.append(id)
                }
            }
        }
    }

    // MARK: App state

    /// `not_running` when iOS launched the app for this delivery, otherwise `background` or `foreground`.
    private var appState: String {
        lock.withLock {
            if active { return "foreground" }
            if !everActive, Date().timeIntervalSince(createdAt) < Self.launchWindow { return "not_running" }
            return "background"
        }
    }

    /// UIKit's notification names, spelled out so this nonisolated class needs no main-actor UIKit symbol.
    private func observeAppState() {
        let center = NotificationCenter.default
        let became = Notification.Name("UIApplicationDidBecomeActiveNotification")
        let resigned = Notification.Name("UIApplicationWillResignActiveNotification")
        observers = [
            center.addObserver(forName: became, object: nil, queue: nil) { [weak self] _ in self?.setActive(true) },
            center.addObserver(forName: resigned, object: nil, queue: nil) { [weak self] _ in self?.setActive(false) }
        ]
    }

    private func setActive(_ value: Bool) {
        lock.withLock {
            active = value
            if value { everActive = true }
        }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        guard state == .activated else { return }
        let handler = lock.withLock {
            if eraseJournal.pending() != nil {
                publishPendingErase(session)
                return nil as (@Sendable () -> Void)?
            }
            guard !retired else { return nil }
            for id in pendingLogRequests { session.transferUserInfo([PilotLogMessage.requestKey: id]) }
            pendingLogRequests = []
            if let held = heldContext, let body = try? WatchPayloadCodec.encode(held) {
                try? update(held, body: body)
            }
            heldContext = nil
            return onActivated
        }
        handler?()
        replayReceivedContext(session)
    }

    /// WatchConnectivity's cached copy of the watch's latest context, applied again at every activation: a floor it
    /// delivered while the app died before saving it would otherwise be lost, since an identical context is not
    /// delivered twice. As a replay it applies only to its own install.
    private func replayReceivedContext(_ session: WCSession) {
        guard let body = try? WatchPayloadCodec.body(of: session.receivedApplicationContext),
              (try? WatchPayloadCodec.decodeWatchContext(body))?.ackedSeq != nil else { return }
        hand(.storedWatchContext(body), info: session.receivedApplicationContext)
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable, session.activationState == .activated else { return }
        lock.withLock { publishPendingErase(session) }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let receipt = WatchErase.Receipt(userInfo: userInfo) {
            try? acceptReceipt(receipt, session: session)
            return
        }
        // Batches and pings keep coming while the watch's context is unchanged: they are what says it is alive,
        // dated by the watch's own send time, so a long-queued ping or a duplicate batch does not count as now.
        if let ping = PresencePing(userInfo: userInfo) {
            hand(.presencePing(ping), info: userInfo, heard: true)
            return
        }
        guard let body = try? WatchPayloadCodec.body(of: userInfo) else { return }
        hand(.batch(body), info: userInfo, heard: true)
    }

    /// A presence ping sent as a message: the watch woke this app for it. It takes the same path as a queued
    /// ping, and the answer goes back as a queued transfer.
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let ping = PresencePing(userInfo: message) else { return }
        hand(.presencePing(ping), info: message, heard: true)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let receipt = WatchErase.Receipt(userInfo: applicationContext) {
            try? acceptReceipt(receipt, session: session)
            return
        }
        guard let body = try? WatchPayloadCodec.body(of: applicationContext) else { return }
        hand(.watchContext(body), info: applicationContext)
    }

    private func hand(_ inbound: WatchInbound, info: [String: Any], heard: Bool = false) {
        let target: PhoneWatchReceiver? = lock.withLock {
            guard !retired, eraseJournal.allowsTraffic(sentAt: info[WatchErase.sentAtKey] as? Date) else { return nil }
            if heard { watchContexts.noteInbound(info) }
            // An ordinary context updates the state without counting as a fresh contact.
            if case .watchContext(let body) = inbound, let context = try? WatchPayloadCodec.decodeWatchContext(body) {
                watchContexts.save(ReceivedWatchContext(context, receivedAt: Date(), reportedAt: nil))
            }
            if receiver == nil { early.append(inbound) }
            return receiver
        }
        target?.deliver(inbound)
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        lock.withLock {
            guard !retired, eraseJournal.allowsTraffic(sentAt: file.metadata?[WatchErase.sentAtKey] as? Date) else { return }
            saveLog(file)
        }
    }

    private func saveLog(_ file: WCSessionFile) {
        let manager = FileManager.default
        let id = file.metadata?[PilotLogMessage.requestKey] as? String
        // A unique name for each export, even when the build and commit have not changed.
        let name = "\(UUID().uuidString)-\(file.fileURL.lastPathComponent)"
        let target = watchLogDirectory.appendingPathComponent(name)
        let result: Result<URL, any Error>
        do {
            try manager.createDirectory(at: watchLogDirectory, withIntermediateDirectories: true)
            try manager.moveItem(at: file.fileURL, to: target)
            PilotLogExport.keepOnly(target, in: watchLogDirectory)
            result = .success(target)
        } catch {
            result = .failure(error)
        }
        if let id { Task { await logRequests.complete(id: id, result: result) } }
    }
}

// Reset transport
extension WatchConnectivityLink {
    /// Stops the old runtime before its defaults and store are removed. The reset command can still go out.
    func retire() {
        lock.withLock {
            retired = true
            receiver = nil
            early = []
            phoneFix = nil
            phoneStill = nil
            onActivated = nil
            heldContext = nil
            pendingLogRequests = []
            guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
            let session = WCSession.default
            for transfer in session.outstandingUserInfoTransfers where WatchErase(userInfo: transfer.userInfo) == nil {
                transfer.cancel()
            }
        }
    }

    func eraseWatch(_ request: WatchErase) async throws -> WatchEraseDelivery.Outcome {
        guard WCSession.isSupported() else { return .noWatch }
        let session = WCSession.default
        if session.activationState == .activated, !session.isPaired, eraseJournal.pending() == nil { return .noWatch }
        let delivery = WatchEraseDelivery(queue: eraseJournal.queue) { request in
            if self.eraseJournal.completed(request) { return .erased }
            self.activate()
            let activeSession = WCSession.default
            guard activeSession.activationState == .activated, activeSession.isReachable else { return nil }
            return try await self.requestImmediateErase(request, session: activeSession)
        }
        return try await delivery.send(request)
    }

    private func requestImmediateErase(_ request: WatchErase, session: WCSession) async throws -> WatchEraseDelivery.Outcome? {
        let (replies, reply) = AsyncStream.makeStream(of: WatchErase.Receipt?.self)
        let deadline = Task {
            try? await Task.sleep(for: .seconds(2))
            reply.finish()
        }
        defer { deadline.cancel(); reply.finish() }
        session.sendMessage(request.userInfo) { @Sendable info in
            reply.yield(WatchErase.Receipt(userInfo: info))
            reply.finish()
        } errorHandler: { @Sendable _ in reply.finish() }
        var iterator = replies.makeAsyncIterator()
        guard let event = await iterator.next() else { return eraseJournal.completed(request) ? .erased : nil }
        guard let receipt = event, receipt.id == request.id else { throw WatchEraseDelivery.Failure.watchCouldNotErase }
        try acceptReceipt(receipt, session: session)
        return .erased
    }

    /// Persisted on the phone until the watch confirms erasure. WC's queued transfer and latest context
    /// both carry the request, so delivery doesn't depend on the two apps being open together.
    private func publishPendingErase(_ session: WCSession) {
        guard let request = eraseJournal.pending(), session.isPaired else { return }
        for transfer in session.outstandingUserInfoTransfers where WatchErase(userInfo: transfer.userInfo)?.id != request.id {
            transfer.cancel()
        }
        if !session.outstandingUserInfoTransfers.contains(where: { WatchErase(userInfo: $0.userInfo)?.id == request.id }) {
            session.transferUserInfo(request.userInfo)
        }
        try? session.updateApplicationContext(request.userInfo)
    }

    private func acceptReceipt(_ receipt: WatchErase.Receipt, session: WCSession) throws {
        try lock.withLock {
            guard eraseJournal.pending()?.id == receipt.id else { return }
            try eraseJournal.acknowledge(receipt)
            if let heldContext, !retired {
                try? update(heldContext, body: WatchPayloadCodec.encode(heldContext))
                self.heldContext = nil
            } else {
                try? session.updateApplicationContext([:])
            }
        }
    }
}
