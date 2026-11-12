import Foundation
import TrackexCore

/// The phone's settings that every context carries besides the heartbeat and the acknowledgement.
public struct PhoneContextSettings: Sendable, Hashable {
    public var zones: [ZoneCircle]
    public var mode: WatchMode
    public var staleAfterSeconds: Int
    public var configVersion: Int

    public init(zones: [ZoneCircle], mode: WatchMode, staleAfterSeconds: Int, configVersion: Int) {
        self.zones = zones
        self.mode = mode
        self.staleAfterSeconds = staleAfterSeconds
        self.configVersion = configVersion
    }
}

/// The phone side of interface 7. A batch is committed through `PointSink` (points, pending-upload
/// rows, the `(installID, seq)` record and `acked_seq` in one transaction) and only then is the
/// whole context published: heartbeat, zones and acknowledgement together. A commit that throws
/// publishes nothing, so the watch keeps the batch and sends it again.
public actor WatchBatchReceiver {
    public typealias Publish = @Sendable (PhoneContext) async throws -> Void

    private let sink: any PointSink
    private let settings: @Sendable () async -> PhoneContextSettings
    private let now: @Sendable () -> Date
    private let publish: Publish
    /// The install whose acknowledgement the context carries: the latest one with a committed batch.
    public private(set) var currentInstallID: UUID?
    /// Highest `acked_seq` seen per install; it only grows, so interleaved commits never publish a lower one.
    private var acked: [UUID: Int] = [:]

    public init(
        sink: any PointSink,
        settings: @escaping @Sendable () async -> PhoneContextSettings,
        now: @escaping @Sendable () -> Date = { Date() },
        publish: @escaping Publish
    ) {
        self.sink = sink
        self.settings = settings
        self.now = now
        self.publish = publish
    }

    /// Every launch: republishes the stored `acked_seq` of the install the phone last committed
    /// (persisted by the caller), or a context with a null ack when there is none.
    @discardableResult
    public func launch(installID: UUID?) async throws -> PhoneContext {
        currentInstallID = installID
        if let installID { acked[installID] = max(acked[installID] ?? 0, try await sink.ackedSeq(installID: installID)) }
        return try await publishContext()
    }

    /// Decodes and receives one `transferUserInfo` body.
    @discardableResult
    public func receive(payload: Data) async throws -> PointSinkReceipt {
        try await receive(try WatchPayloadCodec.decodeBatch(payload))
    }

    /// Commits a batch, then publishes the context with its acknowledgement. A repeated batch
    /// writes nothing and republishes the acknowledgement, which repairs a lost one.
    @discardableResult
    public func receive(_ batch: WatchBatch) async throws -> PointSinkReceipt {
        let receipt = try await sink.commit(batch.points, origin: .watch(batch.key), endOfStream: false)
        var seq = receipt.ackedSeq ?? 0
        if receipt.ackedSeq == nil { seq = try await sink.ackedSeq(installID: batch.installID) }
        acked[batch.installID] = max(acked[batch.installID] ?? 0, seq)
        currentInstallID = batch.installID
        try await publishContext()
        return receipt
    }

    /// Publishes the whole context with a fresh heartbeat (heartbeat timer, zone or settings change).
    @discardableResult
    public func publishContext() async throws -> PhoneContext {
        let s = await settings()
        let ack = currentInstallID.map { WatchAck(installID: $0, ackedSeq: acked[$0] ?? 0) }
        let context = PhoneContext(
            heartbeatAt: now(), zones: s.zones, mode: s.mode, staleAfterSeconds: s.staleAfterSeconds,
            configVersion: s.configVersion, ack: ack)
        try await publish(context)
        return context
    }
}
