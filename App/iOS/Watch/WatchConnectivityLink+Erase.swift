import Foundation
import TrackexWatchSync
import WatchConnectivity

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
        await activateForErase()
        if session.activationState == .activated, !Self.hasWatchApp(session) {
            try lock.withLock { try eraseJournal.discardPending() }
            return .noWatch
        }
        let delivery = WatchEraseDelivery(queue: eraseJournal.queue) { request in
            if self.eraseJournal.completed(request) { return .erased }
            // Use the journalled envelope for immediate delivery as well as both queued routes.
            guard let pending = self.eraseJournal.pending(), pending.id == request.id else { return nil }
            let session = WCSession.default
            let active = self.lock.withLock {
                guard session.activationState == .activated else { return false }
                self.publishPendingErase(session)
                return true
            }
            guard active else { return nil }
            guard Self.hasWatchApp(session) else { return .noWatch }
            guard session.isReachable else { return nil }
            return await self.requestImmediateErase(pending, session: session)
        }
        return try await delivery.send(request)
    }

    private static func hasWatchApp(_ session: WCSession) -> Bool {
        session.isPaired && session.isWatchAppInstalled
    }

    private func activateForErase() async {
        let (events, event) = AsyncStream.makeStream(of: Void.self)
        lock.withLock { eraseActivation = event }
        activate()
        // A failed or stalled activation leaves pairing unknown and the reset queued for a later activation.
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            event.finish()
        }
        defer {
            deadline.cancel()
            lock.withLock { eraseActivation = nil }
        }
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
    }

    private func requestImmediateErase(_ request: WatchErase, session: WCSession) async -> WatchEraseDelivery.Outcome? {
        let (replies, reply) = AsyncStream.makeStream(of: WatchErase.Receipt.self)
        // Use WatchConnectivity's reply or transport error. A local timer could report a slow erase as queued.
        session.sendMessage(request.userInfo) { @Sendable info in
            if let receipt = WatchErase.Receipt(userInfo: info) { reply.yield(receipt) }
            reply.finish()
        } errorHandler: { @Sendable _ in reply.finish() }
        var iterator = replies.makeAsyncIterator()
        if let receipt = await iterator.next(), receipt.id == request.id {
            try? acceptReceipt(receipt, session: session)
        }
        return eraseJournal.completed(request) ? .erased : nil
    }

    /// Persisted on the phone until the watch confirms erasure. WC's queued transfer and latest context
    /// both carry the request, so delivery doesn't depend on the two apps being open together.
    func publishPendingErase(_ session: WCSession) {
        guard let request = eraseJournal.pending() else { return }
        guard Self.hasWatchApp(session) else {
            if (try? eraseJournal.discardPending()) != nil { Self.notifyEraseResolved() }
            return
        }
        for transfer in session.outstandingUserInfoTransfers where WatchErase(userInfo: transfer.userInfo)?.id != request.id {
            transfer.cancel()
        }
        if !session.outstandingUserInfoTransfers.contains(where: { WatchErase(userInfo: $0.userInfo)?.id == request.id }) {
            session.transferUserInfo(request.userInfo)
        }
        try? session.updateApplicationContext(request.userInfo)
    }

    private static func notifyEraseResolved() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: WatchEraseJournal.didResolve, object: nil) }
    }

    func acceptReceipt(_ receipt: WatchErase.Receipt, session: WCSession) throws {
        try lock.withLock {
            guard eraseJournal.pending()?.id == receipt.id else { return }
            try eraseJournal.acknowledge(receipt)
            Self.notifyEraseResolved()
            if let heldContext, !retired {
                try? update(heldContext, body: WatchPayloadCodec.encode(heldContext))
                self.heldContext = nil
            } else {
                try? session.updateApplicationContext([:])
            }
        }
    }
}
