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
    private let inbox: AsyncStream<WatchInbound>
    private let inboxInput: AsyncStream<WatchInbound>.Continuation

    public init(
        sink: any PointSink, publisher: PhoneContextPublisher, installs: any WatchInstallStoring,
        diagnostics: (any DiagnosticsLog)? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sink = sink
        self.publisher = publisher
        self.installs = installs
        self.diagnostics = diagnostics
        self.now = now
        (inbox, inboxInput) = AsyncStream.makeStream(of: WatchInbound.self, bufferingPolicy: .unbounded)
    }

    /// Queues a delivery; safe from the WatchConnectivity delegate queue, before or after `run` starts.
    public nonisolated func deliver(_ inbound: WatchInbound) {
        inboxInput.yield(inbound)
    }

    /// Lets `run` return once the queued deliveries are handled.
    public nonisolated func finishInbox() {
        inboxInput.finish()
    }

    /// Call once per process launch: publishes the launch context, then handles every delivery in
    /// arrival order until `finishInbox`. A failure is recorded and the next delivery is handled.
    public func run(zones: [ZoneCircle]?) async {
        do {
            try await launch(zones: zones)
        } catch {
            record(.heartbeat, ["direction": .string("sent"), "failed": .bool(true), "op": .string("launch"),
                                "error": .string("\(error)")])
        }
        for await inbound in inbox {
            switch inbound {
            case .batch(let body):
                do {
                    try await receive(payload: body)
                } catch {
                    record(.transfer, ["direction": .string("received"), "committed": .bool(false),
                                       "error": .string("\(error)")])
                }
            case .watchContext(let body):
                receive(watchContext: body)
            }
        }
    }

    /// Every launch: publishes the whole context with `zones` (nil keeps the held ones) and the stored
    /// `acked_seq` of the install the phone last received from. When the store cannot be read the
    /// context still goes out, with the acknowledgement held, and the error is thrown afterwards.
    @discardableResult
    public func launch(zones: [ZoneCircle]?) async throws -> PhoneContext {
        guard let installID = installs.load() else { return try await publisher.launch(zones: zones) }
        let acked: Int
        do {
            acked = try await sink.ackedSeq(installID: installID)
        } catch {
            _ = try? await publisher.launch(zones: zones)
            throw error
        }
        return try await publisher.launch(zones: zones, ack: WatchAck(installID: installID, ackedSeq: acked))
    }

    /// Decodes and receives one `transferUserInfo` body.
    @discardableResult
    public func receive(payload: Data) async throws -> PointSinkReceipt {
        try await receive(WatchPayloadCodec.decodeBatch(payload))
    }

    /// Commits the batch, then publishes the context with its acknowledgement.
    @discardableResult
    public func receive(_ batch: WatchBatch) async throws -> PointSinkReceipt {
        // Saved first, so a launch after any later step republishes this install's stored value.
        installs.save(batch.installID)
        let receipt = try await sink.commit(batch.points, origin: .watch(batch.key), endOfStream: false)
        var acked = receipt.ackedSeq ?? 0
        if receipt.ackedSeq == nil { acked = try await sink.ackedSeq(installID: batch.installID) }
        record(.transfer, [
            "direction": .string("received"), "install_id": .string(batch.installID.uuidString),
            "seq": .int(batch.seq), "count": .int(batch.points.count), "stored": .int(receipt.stored),
            "committed": .bool(!receipt.repeatedBatch), "acked_seq": .int(acked)
        ])
        try await publisher.setAck(WatchAck(installID: batch.installID, ackedSeq: acked))
        return receipt
    }

    /// The watch's own application context, recorded for Diagnostics.
    public func receive(watchContext body: Data) {
        do {
            let context = try WatchPayloadCodec.decodeWatchContext(body)
            record(.heartbeat, [
                "direction": .string("watch_context"), "install_id": .string(context.installID.uuidString),
                "state": .string(context.state.rawValue), "last_seq": .int(context.lastSeq)
            ])
        } catch {
            record(.heartbeat, ["direction": .string("watch_context"), "error": .string("\(error)")])
        }
    }

    private func record(_ kind: DiagnosticsKind, _ fields: [String: DiagnosticsValue]) {
        diagnostics?.record(DiagnosticsEvent(time: now(), kind: kind, fields: fields))
    }
}
