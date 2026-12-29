import Foundation
import TrackexCore

/// One `WatchInbound`, validated and decoded once when it is made, so erase admission, context recording and the
/// receiver share that result. Make it outside any lock. A payload that does not decode keeps its error, so each
/// reader still treats it as it treats a malformed body.
public struct WatchDelivery: Sendable {
    /// A decoded batch with the times of its first and last fix.
    public struct Batch: Sendable {
        public let value: WatchBatch
        public let oldestFix: Date?
        public let newestFix: Date?

        init(_ value: WatchBatch) {
            var oldest: Date?, newest: Date?
            for point in value.points {
                let time = point.timestamp
                if oldest.map({ time < $0 }) ?? true { oldest = time }
                if newest.map({ time > $0 }) ?? true { newest = time }
            }
            self.value = value
            oldestFix = oldest
            newestFix = newest
        }
    }

    enum Payload: Sendable {
        case batch(Result<Batch, any Error>)
        case watchContext(Result<WatchContext, any Error>, replay: Bool)
        case presencePing(PresencePing)
    }

    /// How bodies are read; tests replace it to count the reads.
    struct Decoder: Sendable {
        var batch: @Sendable (Data) throws -> WatchBatch = { try WatchPayloadCodec.decodeBatch($0) }
        var context: @Sendable (Data) throws -> WatchContext = { try WatchPayloadCodec.decodeWatchContext($0) }
    }

    let payload: Payload

    public init(_ inbound: WatchInbound) { self.init(inbound, decoder: Decoder()) }

    init(_ inbound: WatchInbound, decoder: Decoder) {
        switch inbound {
        case .batch(let body):
            payload = .batch(Result { Batch(try decoder.batch(body)) })
        case .watchContext(let body):
            payload = .watchContext(Result { try decoder.context(body) }, replay: false)
        case .storedWatchContext(let body):
            payload = .watchContext(Result { try decoder.context(body) }, replay: true)
        case .presencePing(let ping):
            payload = .presencePing(ping)
        }
    }

    /// The phone's saved copy of a context, replayed. The encoder's self-check is its one validation; nil when
    /// it fails.
    init?(stored context: WatchContext) {
        guard (try? WatchPayloadCodec.encode(context)) != nil else { return nil }
        payload = .watchContext(.success(context), replay: true)
    }

    /// The install a batch or a context names; nil for a ping or a payload that did not decode.
    public var installID: UUID? {
        switch payload {
        case .batch(let batch): (try? batch.get())?.value.installID
        case .watchContext: context?.installID
        case .presencePing: nil
        }
    }

    /// A batch's earliest fix.
    public var oldestFix: Date? {
        guard case .batch(let batch) = payload else { return nil }
        return (try? batch.get())?.oldestFix
    }

    /// When the watch sent this, as far as it says: a ping's own time or a batch's newest fix.
    public var sentAt: Date? {
        switch payload {
        case .batch(let batch): (try? batch.get())?.newestFix
        case .watchContext: nil
        case .presencePing(let ping): ping.sentAt
        }
    }

    /// The context, when this is one that decoded.
    public var context: WatchContext? {
        guard case .watchContext(let context, _) = payload else { return nil }
        return try? context.get()
    }
}
