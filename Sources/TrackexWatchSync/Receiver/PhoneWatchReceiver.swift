import Foundation
import TrackexCore

/// Where the phone keeps, between launches, the watch install whose acknowledgement it publishes.
public protocol WatchInstallStoring: Sendable {
    func load() -> UUID?
    func save(_ id: UUID)
}

/// One WatchConnectivity delivery from the watch, as the envelope body.
public enum WatchInbound: Sendable, Hashable {
    /// A `transferUserInfo` batch.
    case batch(Data)
    /// The watch's own application context.
    case watchContext(Data)
    /// A watch context the phone already had: its saved copy at launch, or WatchConnectivity's
    /// `receivedApplicationContext` at activation. It applies only to its own install (`receive(watchContext:replay:)`).
    case storedWatchContext(Data)
    /// A presence ping: the watch asks whether the phone is near.
    case presencePing(PresencePing)
}

/// Sends the phone's answer to a presence ping (its own `transferUserInfo` message) and returns what it sent.
public typealias PresenceAnswerSender = @Sendable (PresencePing) async throws -> PresenceAnswer

/// The phone app's state, read when a batch is handled: `not_running`, `background` or `foreground`.
private final class AppStateSource: @unchecked Sendable {
    private let lock = NSLock()
    private var read: (@Sendable () -> String?)?

    func set(_ read: @escaping @Sendable () -> String?) { lock.withLock { self.read = read } }
    func current() -> String? { lock.withLock { read }?() }
}

/// Where the answer to a presence ping goes; set once by the app before deliveries arrive.
private final class AnswerSenderSource: @unchecked Sendable {
    private let lock = NSLock()
    private var send: PresenceAnswerSender?

    func set(_ send: @escaping PresenceAnswerSender) { lock.withLock { self.send = send } }
    func current() -> PresenceAnswerSender? { lock.withLock { send } }
}

/// The phone side of interface 7 over the real store.
///
/// Each received batch goes to `PointSink.commit` (source `watch`; the sink applies zones and
/// tombstones and writes the points, their pending-upload rows, the `(install_id, seq)` record and the
/// new contiguous `acked_seq` in one transaction); only after it returns is the whole context published
/// through `PhoneContextPublisher`, so the watch never deletes a batch that is not stored. A batch above a
/// gap is held by the sink and does not move `acked_seq`; a repeated batch adds nothing and republishes the
/// acknowledgement, which repairs a lost one. A commit that throws publishes nothing, so the watch sends
/// the batch again.
///
/// Deliveries are queued by `deliver` from any thread and handled one at a time, in arrival order, by
/// `run`, which first publishes the stored zones and `acked_seq` (every launch, including the background
/// launch iOS makes to hand over a queued transfer). So a delivery that arrives before the receiver runs
/// is kept, and no acknowledgement is published before the launch context.
public actor PhoneWatchReceiver {
    private let sink: any PointSink
    private let publisher: PhoneContextPublisher
    private let installs: any WatchInstallStoring
    private let diagnostics: (any DiagnosticsLog)?
    private let now: @Sendable () -> Date
    private let inbox: AsyncStream<WatchDelivery>
    private let inboxInput: AsyncStream<WatchDelivery>.Continuation
    private let appState = AppStateSource()
    private let answerSender = AnswerSenderSource()
    private let holdTime: @Sendable (@Sendable () async -> Void) async -> Void

    /// `holdTime` runs the whole answer to a presence ping (the send, the context and the diagnostics line); the
    /// app passes a background-time grant so iOS cannot suspend it midway. By default the body runs directly.
    public init(
        sink: any PointSink, publisher: PhoneContextPublisher, installs: any WatchInstallStoring,
        diagnostics: (any DiagnosticsLog)? = nil, now: @escaping @Sendable () -> Date = { Date() },
        holdTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { await $0() }
    ) {
        self.holdTime = holdTime
        self.sink = sink
        self.publisher = publisher
        self.installs = installs
        self.diagnostics = diagnostics
        self.now = now
        (inbox, inboxInput) = AsyncStream.makeStream(of: WatchDelivery.self, bufferingPolicy: .unbounded)
    }

    /// Queues a delivery; safe from the WatchConnectivity delegate queue, before or after `run` starts.
    public nonisolated func deliver(_ inbound: WatchInbound) {
        deliver(WatchDelivery(inbound))
    }

    /// `deliver(_:)` for a delivery the caller has already decoded.
    public nonisolated func deliver(_ delivery: WatchDelivery) {
        inboxInput.yield(delivery)
    }

    /// Where the `received` line's `app_state` comes from; set once by the app before deliveries arrive.
    public nonisolated func setAppStateProvider(_ provider: @escaping @Sendable () -> String?) {
        appState.set(provider)
    }

    /// How the answer to a presence ping is sent; set once by the app before deliveries arrive. Without it the
    /// phone answers with its context only.
    public nonisolated func setPresenceAnswerSender(_ send: @escaping PresenceAnswerSender) {
        answerSender.set(send)
    }

    /// Lets `run` return once the queued deliveries are handled.
    public nonisolated func finishInbox() {
        inboxInput.finish()
    }

    /// Call once per process launch: publishes the launch context, then handles every delivery in
    /// arrival order until `finishInbox`. A failure is recorded and the next delivery is handled.
    /// `zonesAsOf` and `unless` are as for `launch`; `launched` runs once the launch context went out or failed.
    public func run(
        zones: [ZoneCircle]?, zonesAsOf: Int64? = nil, unless: @Sendable (PhoneContext) -> Bool = { _ in false },
        launched: @Sendable () -> Void = {}
    ) async {
        guard !Task.isCancelled else { return }
        do {
            try await launch(zones: zones, zonesAsOf: zonesAsOf, unless: unless)
        } catch {
            record(.heartbeat, ["direction": .string("sent"), "failed": .bool(true), "op": .string("launch"),
                                "error": .string("\(error)")])
        }
        launched()
        for await delivery in inbox {
            guard !Task.isCancelled else { return }
            switch delivery.payload {
            case .batch(let batch):
                do {
                    try await receive(batch.get().value)
                } catch {
                    record(.transfer, ["direction": .string("received"), "committed": .bool(false),
                                       "error": .string("\(error)")])
                }
            case .watchContext(let context, let replay):
                await receive(context, replay: replay)
            case .presencePing(let ping):
                await answer(ping)
            }
        }
    }

    /// Every launch: publishes the whole context with `zones` (nil keeps the held ones) and the stored
    /// `acked_seq` of the install the phone last received from. When the store cannot be read the
    /// context still goes out, with the acknowledgement held, and the error is thrown afterwards.
    ///
    /// `zonesAsOf` is the publisher's `zonesGeneration` read before the `zones` snapshot; nil reads it on
    /// entry. A zone update published meanwhile (during the acknowledgement read) wins over the snapshot.
    /// `unless` is as for `PhoneContextPublisher.launch`.
    @discardableResult
    public func launch(
        zones: [ZoneCircle]?, zonesAsOf: Int64? = nil, unless: @Sendable (PhoneContext) -> Bool = { _ in false }
    ) async throws -> PhoneContext {
        var asOf = zonesAsOf
        if asOf == nil { asOf = await publisher.zonesGeneration }
        guard let installID = installs.load() else {
            return try await publisher.launch(zones: zones, zonesAsOf: asOf, unless: unless)
        }
        let acked: Int
        do {
            acked = try await sink.ackedSeq(installID: installID)
        } catch {
            _ = try? await publisher.launch(zones: zones, zonesAsOf: asOf, unless: unless)
            throw error
        }
        return try await publisher.launch(
            zones: zones, ack: WatchAck(installID: installID, ackedSeq: acked), zonesAsOf: asOf, unless: unless)
    }

    /// Decodes and receives one `transferUserInfo` body.
    @discardableResult
    public func receive(payload: Data) async throws -> PointSinkReceipt {
        try await receive(WatchPayloadCodec.decodeBatch(payload))
    }

    /// Posted on the default centre, with the receiver as the object, after a watch batch was committed or a floor raised:
    /// the stored acknowledgement may have moved although no point was stored (Upload details' watch count).
    public static let didAcknowledge = Notification.Name("trackex.watch.batchAcknowledged")

    /// Commits the batch, then publishes the context with its acknowledgement.
    @discardableResult
    public func receive(_ batch: WatchBatch) async throws -> PointSinkReceipt {
        // Saved first, so a launch after any later step republishes this install's stored value.
        installs.save(batch.installID)
        let receipt = try await sink.commit(batch.points, origin: .watch(batch.key), endOfStream: true)
        ReceivedWatchContextStore.postOnMain(Self.didAcknowledge, object: self)
        var acked = receipt.ackedSeq ?? 0
        if receipt.ackedSeq == nil { acked = try await sink.ackedSeq(installID: batch.installID) }
        var fields: [String: DiagnosticsValue] = [
            "direction": .string("received"), "install_id": .string(batch.installID.uuidString),
            "seq": .int(batch.seq), "count": .int(batch.points.count), "stored": .int(receipt.stored),
            "committed": .bool(!receipt.repeatedBatch), "acked_seq": .int(acked),
            "timestamps": .string(Self.timestamps(of: batch))
        ]
        if let state = appState.current() { fields["app_state"] = .string(state) }
        record(.transfer, fields)
        try await publisher.setAck(WatchAck(installID: batch.installID, ackedSeq: acked))
        return receipt
    }

    /// The watch's own application context, recorded for Diagnostics. A schema 2 context with a floor above 0
    /// raises the stored `acked_seq` to it (`applyFloor`); a failure is recorded and changes nothing. `replay` marks a
    /// context the phone already had (`WatchInbound.storedWatchContext`).
    public func receive(watchContext body: Data, replay: Bool = false) async {
        await receive(Result { try WatchPayloadCodec.decodeWatchContext(body) }, replay: replay)
    }

    private func receive(_ decoded: Result<WatchContext, any Error>, replay: Bool) async {
        let context: WatchContext
        do {
            context = try decoded.get()
        } catch {
            record(.heartbeat, ["direction": .string("watch_context"), "error": .string("\(error)")])
            return
        }
        var fields: [String: DiagnosticsValue] = [
            "direction": .string("watch_context"), "install_id": .string(context.installID.uuidString),
            "state": .string(context.state.rawValue), "last_seq": .int(context.lastSeq)
        ]
        if let floor = context.ackedSeq { fields["acked_seq"] = .int(floor) }
        if replay { fields["replay"] = .bool(true) }
        record(.heartbeat, fields)
        do {
            try await applyFloor(context, replay: replay)
        } catch {
            record(.transfer, ["direction": .string("floor"), "install_id": .string(context.installID.uuidString),
                               "committed": .bool(false), "error": .string("\(error)")])
        }
    }

    /// The watch's floor (DEC-056): every batch `1...ackedSeq` was acknowledged and deleted on the watch. Raises
    /// the stored `acked_seq` to it, committing the held batches it releases, then publishes the whole context with
    /// the new acknowledgement, as after a batch commit. It also publishes when the floor did not move but the
    /// held acknowledgement is not the stored one for this install (the phone lost its install record). Returns nil
    /// for a schema 1 context or a floor of 0.
    ///
    /// A `replay` of another install than the current one raises only that install's stored floor: it never replaces
    /// the current install or publishes that install's ack, which would supersede the current install's delivery.
    @discardableResult
    public func applyFloor(_ context: WatchContext, replay: Bool = false) async throws -> PointSinkReceipt? {
        guard let floor = context.ackedSeq, floor > 0 else { return nil }
        let installID = context.installID
        if replay, let current = installs.load(), current != installID {
            return try await sink.raiseFloor(installID: installID, ackedThrough: floor)
        }
        // Saved first, so a launch after any later step republishes this install's stored value.
        installs.save(installID)
        let receipt = try await sink.raiseFloor(installID: installID, ackedThrough: floor)
        if receipt.floorRaised { ReceivedWatchContextStore.postOnMain(Self.didAcknowledge, object: self) }
        var acked = receipt.ackedSeq ?? 0
        if receipt.ackedSeq == nil { acked = try await sink.ackedSeq(installID: installID) }
        let held = await publisher.current().ack
        guard receipt.floorRaised || held?.installID != installID || (held?.ackedSeq ?? 0) < acked else { return receipt }
        if receipt.floorRaised {
            record(.transfer, [
                "direction": .string("floor"), "install_id": .string(installID.uuidString), "floor": .int(floor),
                "stored": .int(receipt.stored), "committed": .bool(true), "acked_seq": .int(acked)
            ])
        }
        try await publisher.setAck(WatchAck(installID: installID, ackedSeq: acked))
        return receipt
    }

    /// At launch: the last watch context the phone received, applied again after the launch context, so a floor
    /// that arrived before a crash or a store reset is not lost (WatchConnectivity does not redeliver an
    /// unchanged context). As a replay it applies only to its own install.
    public nonisolated func deliverStored(_ stored: ReceivedWatchContext?) {
        guard let stored, stored.ackedSeq != nil, let delivery = WatchDelivery(stored: stored.context) else { return }
        deliver(delivery)
    }

    /// A presence ping: first the answer, which echoes the ping id and carries the phone's last known fix so
    /// the watch can tell whether the phone is near, then the whole context with a fresh heartbeat. One
    /// diagnostics line per ping, with no position.
    public func answer(_ ping: PresencePing) async {
        await holdTime { await self.performAnswer(ping) }
    }

    private func performAnswer(_ ping: PresencePing) async {
        var fields: [String: DiagnosticsValue] = [
            "direction": .string("presence_ping"), "id": .string(ping.id.uuidString.lowercased()),
            "age_s": .double(now().timeIntervalSince(ping.sentAt))
        ]
        if let state = appState.current() { fields["app_state"] = .string(state) }
        if let send = answerSender.current() {
            do {
                let sent = try await send(ping)
                fields["answered"] = .bool(true)
                fields["phone_fix"] = .bool(sent.fix != nil)
            } catch {
                fields["answered"] = .bool(false)
                fields["answer_error"] = .string("\(error)")
            }
        }
        do {
            try await publisher.publish()
        } catch {
            fields["failed"] = .bool(true)
            fields["error"] = .string("\(error)")
        }
        record(.heartbeat, fields)
    }

    /// The `ts` of each point, UTC epoch milliseconds, comma-separated: the watch's `fix` line carries the same.
    static func timestamps(of batch: WatchBatch) -> String {
        batch.points.map { String(Int64(($0.timestamp.timeIntervalSince1970 * 1000).rounded())) }.joined(separator: ",")
    }

    private func record(_ kind: DiagnosticsKind, _ fields: [String: DiagnosticsValue]) {
        diagnostics?.record(DiagnosticsEvent(time: now(), kind: kind, fields: fields))
    }
}
