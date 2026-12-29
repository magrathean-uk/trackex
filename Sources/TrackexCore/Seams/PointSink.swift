import Foundation

/// A watch batch identity (interface 7).
public struct WatchBatchKey: Sendable, Hashable {
    public var installID: UUID
    /// Starts at 1; never reused for one `installID`.
    public var seq: Int

    public init(installID: UUID, seq: Int) {
        self.installID = installID
        self.seq = seq
    }
}

/// Which input stream a commit belongs to. The sink keeps one `ZoneFilterState` per stream.
public enum PointOrigin: Sendable, Hashable {
    /// The phone's own tracking engine.
    case phone
    /// One watch batch; the stream is the batch's `installID`.
    case watch(WatchBatchKey)
    /// One HealthKit workout route.
    case health(routeID: String)
    /// One GPX file route.
    case gpx(routeID: String)
    /// One Google Timeline file segment.
    case timeline(routeID: String)

    public var source: PointSource {
        switch self {
        case .phone: .phone
        case .watch: .watch
        case .health: .health
        case .gpx: .gpx
        case .timeline: .timeline
        }
    }
}

public struct PointSinkReceipt: Sendable, Hashable {
    /// Points written with a pending-upload row each (synthetic rim points included).
    public var stored: Int
    public var droppedInZone: Int
    public var droppedByTombstone: Int
    /// Points whose idempotency key (device, timestamp, source) was already stored.
    public var duplicates: Int
    /// For a watch commit: the `acked_seq` to publish (unchanged when a gap remains); nil otherwise.
    public var ackedSeq: Int?
    /// For a watch commit: the `(install_id, seq)` was already recorded or held, so no point was written. Only a break
    /// the first copy did not carry is.
    public var repeatedBatch: Bool
    /// For a phone commit: the newest real phone fix (not synthetic, not a marker) the transaction actually
    /// inserted; nil when it inserted none, and for every other origin.
    public var insertedPhoneFix: Point?
    /// For `raiseFloor`: the stored `acked_seq` moved up to the watch's floor.
    public var floorRaised: Bool
    /// A previously uploaded safe Watch point was requeued to carry a newly recorded privacy gap, or a repeated batch
    /// brought a break for a stored point.
    public var queuedGapCarrier: Bool
    /// Points left out because their instant or local date lies outside years 1 to 9999.
    public var droppedWithoutDate = 0

    public init(
        stored: Int = 0, droppedInZone: Int = 0, droppedByTombstone: Int = 0, duplicates: Int = 0,
        ackedSeq: Int? = nil, repeatedBatch: Bool = false, insertedPhoneFix: Point? = nil, floorRaised: Bool = false,
        queuedGapCarrier: Bool = false
    ) {
        self.floorRaised = floorRaised
        self.queuedGapCarrier = queuedGapCarrier
        self.insertedPhoneFix = insertedPhoneFix
        self.stored = stored
        self.droppedInZone = droppedInZone
        self.droppedByTombstone = droppedByTombstone
        self.duplicates = duplicates
        self.ackedSeq = ackedSeq
        self.repeatedBatch = repeatedBatch
    }
}

/// The only input of the phone store (interfaces 7 and 8).
///
/// `commit` runs as one store transaction: it applies the stored zones through `ZoneFiltering`
/// (with the stream's persisted `ZoneFilterState`) and drops every point that matches a tombstone
/// (day key or circle) and is older than its `deleted_at`; it then writes each remaining point with
/// one pending-upload row and the stream's new filter state. For `.watch(key)` the same transaction
/// also records `(installID, seq)` and the new `acked_seq`: the highest sequence below which every
/// batch of that `installID` is committed. A batch after a gap is stored but does not move
/// `acked_seq`; a repeated `(installID, seq)` writes no point and returns `repeatedBatch`. Nothing is
/// visible before the transaction commits, and the caller publishes the watch context only after
/// `commit` returns. With `endOfStream` the held point (see `ZoneFilterState`) is released inside the
/// same transaction.
public protocol PointSink: Sendable {
    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt
    /// The stored `acked_seq` for an install, republished on every launch; 0 when none.
    func ackedSeq(installID: UUID) async throws -> Int
    /// The watch's floor (interface 7, schema 2): every batch `1...ackedThrough` of `installID` was acknowledged
    /// and deleted on the watch. In one transaction, when `ackedThrough` is above the stored `acked_seq`, stores it,
    /// commits the held batches at or below it and then those that follow on, and returns `floorRaised` with the
    /// new `ackedSeq`. Otherwise writes nothing and returns the current `ackedSeq`.
    func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt
}

extension PointSink {
    /// A sink that keeps no watch state (engine and import test sinks) has no floor to raise.
    public func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        PointSinkReceipt(ackedSeq: try await ackedSeq(installID: installID))
    }
}
