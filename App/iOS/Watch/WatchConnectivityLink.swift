import Foundation
import TrackexCore
import TrackexWatchSync
import UIKit
import WatchConnectivity

/// The WatchConnectivity side of the pilot receiver: forwards `transferUserInfo` batches and the watch's
/// application context to `PilotWatchReceiver`, publishes the phone's context, and keeps the watch's
/// exported log files (`didReceive file`) in `watchLogDirectory` for the share sheet.
final class WatchConnectivityLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    private let watchLogDirectory: URL
    private let lock = NSLock()
    private var receiver: PilotWatchReceiver?
    /// Batches that arrive before the receiver is attached are held and drained on attach.
    private var early: [Data] = []
    private var earlyContexts: [Data] = []
    /// Called once the session is activated: the launch republish can only succeed from then on.
    private var onActivated: (@Sendable () -> Void)?

    init(watchLogDirectory: URL) {
        self.watchLogDirectory = watchLogDirectory
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    func setOnActivated(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        onActivated = handler
        lock.unlock()
    }

    /// Runs the activation handler when the session is usable; any other state does nothing.
    func handleActivation(_ state: WCSessionActivationState) {
        guard state == .activated else { return }
        lock.lock()
        let handler = onActivated
        lock.unlock()
        handler?()
    }

    func attach(_ receiver: PilotWatchReceiver) {
        lock.lock()
        self.receiver = receiver
        let batches = early, contexts = earlyContexts
        early = []
        earlyContexts = []
        lock.unlock()
        Task {
            for body in batches { await receiver.receive(payload: body) }
            for body in contexts { await receiver.receive(watchContext: body) }
        }
    }

    /// Publishes the whole phone context as the application context.
    func send(_ context: PhoneContext) throws {
        let body = try WatchPayloadCodec.encode(context)
        try WCSession.default.updateApplicationContext(WatchPayloadCodec.envelope(body))
    }

    /// Exported log files received from the watch, oldest first.
    func watchLogFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: watchLogDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        handleActivation(state)
    }
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let body = try? WatchPayloadCodec.body(of: userInfo) else { return }
        lock.lock()
        let target = receiver
        if target == nil { early.append(body) }
        lock.unlock()
        if let target { Task { await target.receive(payload: body) } }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let body = try? WatchPayloadCodec.body(of: applicationContext) else { return }
        lock.lock()
        let target = receiver
        if target == nil { earlyContexts.append(body) }
        lock.unlock()
        if let target { Task { await target.receive(watchContext: body) } }
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let manager = FileManager.default
        try? manager.createDirectory(at: watchLogDirectory, withIntermediateDirectories: true)
        let target = watchLogDirectory.appendingPathComponent(file.fileURL.lastPathComponent)
        try? manager.removeItem(at: target)
        try? manager.moveItem(at: file.fileURL, to: target)
    }
}
