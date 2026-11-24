import Foundation
import TrackexWatchSync
import WatchConnectivity

/// WatchConnectivity on the watch (interface 7): receives the phone's application context, sends sequenced
/// batches with `transferUserInfo` and presence pings by the route `PresenceReach` chooses, and publishes the
/// watch's own application context. The bodies are encoded and decoded only by `WatchPayloadCodec`.
@MainActor
final class WatchLink: NSObject, WCSessionDelegate {
    /// A phone context body arrived; `atLaunch` is true for the one WatchConnectivity held from before.
    var onContext: ((Data, _ atLaunch: Bool) -> Void)?
    var onActivated: (() -> Void)?
    var onTransferFinished: ((_ seq: Int?, _ error: String?) -> Void)?
    var onLogRequest: ((String) -> Void)?
    var onLogTransferFinished: ((_ id: String, _ error: String?) -> Void)?
    /// A queued presence ping reached the phone (not yet its app).
    var onPingDelivered: ((PresencePing) -> Void)?
    /// A presence ping sent as a message did not reach the phone, with the error.
    var onPingMessageFailed: ((PresencePing, String) -> Void)?
    /// The phone answered a presence ping.
    var onPresenceAnswer: ((PresenceAnswer) -> Void)?

    private var session: WCSession? { WCSession.isSupported() ? WCSession.default : nil }

    var isActivated: Bool { session?.activationState == .activated }
    var hasContentPending: Bool { session?.hasContentPending ?? false }

    func activate() {
        guard let session else { return }
        if session.delegate !== self { session.delegate = self }
        if session.activationState == .notActivated { session.activate() }
    }

    /// Sequences of the batches WatchConnectivity still has queued.
    func outstandingSeqs() -> Set<Int> {
        guard let session else { return [] }
        return Set(session.outstandingUserInfoTransfers.filter(\.isTransferring).compactMap { Self.seq(of: $0.userInfo) })
    }

    /// Queues each batch; returns the sequences handed to WatchConnectivity.
    func send(_ batches: [WatchBatch]) -> [Int] {
        guard let session, session.activationState == .activated else { return [] }
        var sent: [Int] = []
        for batch in batches {
            guard let body = try? WatchPayloadCodec.encode(batch) else { continue }
            session.transferUserInfo(WatchPayloadCodec.envelope(body))
            sent.append(batch.seq)
        }
        return sent
    }

    /// Sends a presence ping after cancelling every earlier queued one not yet delivered (a superseded ping, or a
    /// copy restored from before a relaunch). While the phone is reachable it goes as a message, which wakes the
    /// phone app in the background (a failure is reported to `onPingMessageFailed`); otherwise it is queued,
    /// which iOS hands to the phone app only when the app next runs. Nil when the session is not activated.
    func sendPresencePing(_ ping: PresencePing) -> PresenceReach.Route? {
        guard let session,
              let route = PresenceReach.route(
                  activated: session.activationState == .activated, reachable: session.isReachable) else { return nil }
        cancelPresencePings()
        switch route {
        case .message:
            // Called on a WatchConnectivity queue, so the handler must not inherit the main actor.
            session.sendMessage(ping.userInfo, replyHandler: nil) { @Sendable [weak self] error in
                let message = "\(error)"
                Task { @MainActor in self?.onPingMessageFailed?(ping, message) }
            }
        case .transfer:
            session.transferUserInfo(ping.userInfo)
        }
        return route
    }

    /// Queues a presence ping whatever the phone's reachability: the fallback after a failed message.
    func queuePresencePing(_ ping: PresencePing) -> Bool {
        guard let session, session.activationState == .activated else { return false }
        cancelPresencePings()
        session.transferUserInfo(ping.userInfo)
        return true
    }

    /// Cancels presence pings WatchConnectivity has not delivered yet: nobody needs their answer any more.
    func cancelPresencePings() {
        guard let session else { return }
        for transfer in session.outstandingUserInfoTransfers where PresencePing(userInfo: transfer.userInfo) != nil {
            transfer.cancel()
        }
    }

    /// Whether WatchConnectivity accepted the context; false when the session is not activated or the update failed.
    @discardableResult
    func publish(_ context: WatchContext) -> Bool {
        guard let session, session.activationState == .activated,
              let body = try? WatchPayloadCodec.encode(context) else { return false }
        do {
            try session.updateApplicationContext(WatchPayloadCodec.envelope(body))
            return true
        } catch {
            return false
        }
    }

    func sendLog(_ url: URL, requestID: String) -> Bool {
        guard let session, session.activationState == .activated else { return false }
        session.transferFile(url, metadata: [PilotLogMessage.requestKey: requestID])
        return true
    }

    nonisolated static func seq(of userInfo: [String: Any]) -> Int? {
        guard let body = try? WatchPayloadCodec.body(of: userInfo) else { return nil }
        return try? WatchPayloadCodec.decodeBatch(body).seq
    }

    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?
    ) {
        var held: Data?
        if activationState == .activated { held = try? WatchPayloadCodec.body(of: session.receivedApplicationContext) }
        Task { @MainActor in
            if let held { self.onContext?(held, true) }
            self.onActivated?()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let body = try? WatchPayloadCodec.body(of: applicationContext) else { return }
        Task { @MainActor in self.onContext?(body, false) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let answer = PresenceAnswer(userInfo: userInfo) {
            Task { @MainActor in self.onPresenceAnswer?(answer) }
            return
        }
        guard let id = PilotLogMessage.requestID(in: userInfo) else { return }
        Task { @MainActor in self.onLogRequest?(id) }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
        guard let id = fileTransfer.file.metadata?[PilotLogMessage.requestKey] as? String else { return }
        let message = error.map { "\($0)" }
        // The transfer is over; the log itself stays in the diagnostics directory for a later retry.
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL.deletingLastPathComponent())
        Task { @MainActor in self.onLogTransferFinished?(id, message) }
    }

    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: (any Error)?) {
        if let ping = PresencePing(userInfo: userInfoTransfer.userInfo) {
            // A cancelled ping also ends here, with an error; only a delivery is worth a line.
            if error == nil { Task { @MainActor in self.onPingDelivered?(ping) } }
            return
        }
        let seq = Self.seq(of: userInfoTransfer.userInfo)
        let message = error.map { "\($0)" }
        Task { @MainActor in self.onTransferFinished?(seq, message) }
    }
}
