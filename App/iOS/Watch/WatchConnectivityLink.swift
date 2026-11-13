import Foundation
import TrackexCore
import TrackexWatchSync
import WatchConnectivity

/// The WatchConnectivity side of the phone: hands each `transferUserInfo` batch and the watch's application
/// context to `PhoneWatchReceiver` (which queues them until it runs, so a transfer that made iOS launch the
/// app is kept; one that arrives before `attach` is held here and handed over on attach), publishes the
/// phone's context, and keeps the watch's exported log files (`didReceive file`) in `watchLogDirectory` for
/// the share sheet.
final class WatchConnectivityLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    private let watchLogDirectory: URL
    private let lock = NSLock()
    private var receiver: PhoneWatchReceiver?
    private var early: [WatchInbound] = []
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
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        guard state == .activated else { return }
        let handler = lock.withLock { onActivated }
        handler?()
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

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
        try? manager.createDirectory(at: watchLogDirectory, withIntermediateDirectories: true)
        let target = watchLogDirectory.appendingPathComponent(file.fileURL.lastPathComponent)
        try? manager.removeItem(at: target)
        try? manager.moveItem(at: file.fileURL, to: target)
    }
}
