import Foundation
import TrackexCore

/// Durable storage for the watch's sync state: one main value and the sealed batches beside it, one value per
/// sequence, so saving a fix never rewrites a sealed batch (#154). Every save replaces its value atomically.
public protocol WatchSyncPersistence: WatchQueueWitnessing {
    func load() throws -> Data?
    func save(_ data: Data) throws
    /// Every stored batch value by sequence.
    func loadBatches() throws -> [Int: Data]
    func saveBatch(_ data: Data, seq: Int) throws
    /// Removing a batch that is not stored is not an error.
    func removeBatch(seq: Int) throws
    /// Moves a main value that cannot be decoded out of the queue's way and keeps it. After it `load` returns nil.
    func setAsideMain() throws
    /// Whether a main value was ever set aside here. With no main value it says that a repair was cut off before the
    /// new one was saved; a first launch has neither.
    func hasSetAsideMain() throws -> Bool
    /// The same for one batch: `loadBatches` no longer lists it.
    func setAsideBatch(seq: Int) throws
    /// The highest sequence the queue has ever saved, kept apart from the main value so an older copy of that value
    /// cannot take it back. Nil when none was saved or what is there is no number; a value that cannot be read throws.
    func loadHighWater() throws -> Int?
    func saveHighWater(_ seq: Int) throws
    /// Keeps a copy of the main value as it is stored, out of the queue's way, before it is rewritten without a point.
    func keepMainAside() throws
    /// The same for one batch.
    func keepBatchAside(seq: Int) throws
}

public enum WatchBatchQueueError: Error, Equatable {
    /// Only points with source `watch` enter the queue.
    case notAWatchPoint
}

/// The watch side of interface 7. Every point is persisted until the phone acknowledges its batch;
/// `installID` is created and persisted at first launch; `seq` is persisted before a batch is
/// returned for sending and is never reused, also after an older copy of the main value comes back
/// (`WatchBatchQueue+Generation.swift`). Every mutation is saved before it takes effect, so a
/// failed save throws and leaves the queue in memory as it was (see `commit` for what is then on disk).
///
/// Storage (#154): the main value holds the install, `lastSeq`, the pending points and the filter checkpoint;
/// each sealed batch is its own value, written once when sealed and removed when acknowledged. A seal writes its
/// batches before the main value that moves `lastSeq` past them, so a batch above `lastSeq` was never returned and
/// is discarded on open; an acknowledgement removes batches in ascending order, so those left are always the ones
/// above the floor. A main value from before (build 14 and earlier) lists its batches inline: opening it writes
/// each one out, then the main value without them, and an interrupted migration simply runs again. What opening
/// puts right (a damaged value, a batch too large to send) is in `WatchBatchQueue+Opening.swift`.
public actor WatchBatchQueue {
    struct Snapshot: Codable, Equatable {
        var installID: UUID
        var lastSeq: Int
        var pending: [Point]
        /// Kept in memory; stored as separate batch values. The main value always carries an empty list, so a
        /// build from before the split still opens it after a rollback (its batches wait in their own values).
        var unacknowledged: [Batch]

        /// The main value as stored.
        var withoutBatches: Snapshot {
            var main = self
            main.unacknowledged = []
            return main
        }
        /// The zone filter's state after the points in `pending` and the batches, written in the same save as the
        /// points it released (issue 80). Absent from files written before it existed.
        var filter: FilterCheckpoint?
        /// A queued point the zones withhold was removed after the last point kept: the next point appended starts
        /// a new segment. Absent (false) from files written before it existed.
        var owedBreak: Bool?
    }

    /// `ZoneFilterState` as stored, with the latest raw fix time it has taken in.
    struct FilterCheckpoint: Codable, Equatable {
        var previousRaw: Point?
        var previousRawInside: Bool
        var held: Point?
        /// Epoch milliseconds of the latest raw fix this checkpoint has taken in; it survives `finish`, which
        /// empties the state. Int64 so it fits a 32-bit watch. Absent from checkpoints written before it existed.
        var consumedThrough: Int64?

        init(_ state: ZoneFilterState, consumedThrough: Int64?) {
            previousRaw = state.previousRaw
            previousRawInside = state.previousRawInside
            held = state.held
            self.consumedThrough = consumedThrough
        }

        var state: ZoneFilterState {
            ZoneFilterState(previousRaw: previousRaw, previousRawInside: previousRawInside, held: held)
        }

        /// The latest raw fix time taken in, also for a checkpoint written before `consumedThrough` existed.
        var through: Int64? { consumedThrough ?? previousRaw?.timestamp.epochMilliseconds }

        /// The tracker's own copy (`stored`) or this checkpoint, whichever is newer. The queue's checkpoint is
        /// written first, so normally the tracker's copy is equal or a write behind it. An older build (build 12)
        /// keeps its filter state only in the tracker's file and leaves this checkpoint untouched when it releases
        /// nothing: a stored raw fix later than every fix this checkpoint took in means that build ran since, and
        /// its state (with the fix it holds) wins.
        func newer(than stored: ZoneFilterState) -> ZoneFilterState {
            guard let storedRaw = stored.previousRaw?.timestamp.epochMilliseconds else { return state }
            guard let through else { return stored }
            return storedRaw > through ? stored : state
        }
    }

    struct Batch: Codable, Equatable {
        var seq: Int
        var points: [Point]
    }

    private let persistence: any WatchSyncPersistence
    private let newInstallID: @Sendable () -> UUID
    private var snapshot: Snapshot
    /// The zones the queue last reconciled against (`reconcile`); every append and seal drops the points they withhold.
    private var zones = ZoneSet(circles: [])
    /// The zone filter checkpoint the queue file held when it was opened; nil for a file without one.
    private nonisolated let openedCheckpoint: FilterCheckpoint?
    /// The latest raw fix time of a tracker state used in place of this queue's checkpoint, or because it has none
    /// (`filterState(orStored:)`); the next checkpoint records it, so a `finish` straight after cannot look older
    /// than that state.
    private var adoptedThrough: Int64?
    /// What opening the queue had to put right, for the diagnostics.
    public nonisolated let openingRepairs: [WatchQueueRepair]

    /// Loads the persisted state, or creates and saves a new install at first launch.
    public init(persistence: any WatchSyncPersistence, newInstallID: @escaping @Sendable () -> UUID = { UUID() }) throws {
        self.persistence = persistence
        self.newInstallID = newInstallID
        let opened = try Self.opened(persistence, newInstallID: newInstallID)
        snapshot = opened.snapshot
        openingRepairs = opened.repairs
        openedCheckpoint = opened.snapshot.filter
    }

    /// The main value: everything but the sealed batches.
    static func encodeMain(_ snapshot: Snapshot) throws -> Data {
        try JSONEncoder().encode(snapshot.withoutBatches)
    }

    /// The zone filter state the queue file held when it was opened; nil for a file without one.
    public nonisolated var openedFilterState: ZoneFilterState? { openedCheckpoint?.state }

    /// As `filterState(orStored:)` for the checkpoint the file held when it was opened: the state the tracker
    /// should hold at launch.
    public nonisolated func openedFilterState(orStored stored: ZoneFilterState) -> ZoneFilterState {
        openedCheckpoint?.newer(than: stored) ?? stored
    }

    public var installID: UUID { snapshot.installID }
    /// The highest sequence assigned so far; 0 before the first batch.
    var lastSeq: Int { snapshot.lastSeq }
    /// Points not yet sealed into a batch.
    public var pendingPointCount: Int { snapshot.pending.count }
    /// Sequences sealed but not yet acknowledged, ascending.
    public var unacknowledgedSeqs: [Int] { snapshot.unacknowledged.map(\.seq) }
    /// Points the phone has not acknowledged yet: the pending ones and those in unacknowledged batches.
    public var unacknowledgedPointCount: Int {
        snapshot.unacknowledged.reduce(snapshot.pending.count) { $0 + $1.points.count }
    }

    /// Persists new points; they are sent by the next `seal`.
    public func append(_ points: [Point]) throws {
        guard points.allSatisfy({ $0.source == .watch }) else { throw WatchBatchQueueError.notAWatchPoint }
        guard !points.isEmpty else { return }
        var next = snapshot
        next.pending += admitted(points, into: &next)
        try commitMain(next)
    }

    /// Removes every queued point the zones withhold (`ZoneSet.withholds`: inside one, or possibly inside one by its
    /// accuracy), from the pending points and from each sealed batch. The next point kept after a removed one carries
    /// `breakBefore`; when none follows yet, the next point appended does. A sealed batch with nothing left is
    /// removed: its number is not used again, and the floor passes it once every batch below it is acknowledged.
    /// Later appends drop withheld points as well, so points the tracker filtered with older zones while this ran
    /// never enter the queue. The filter checkpoint loses a withheld position, also the anchor of a zone since
    /// removed. The tracker calls it before every seal and on every zone change.
    public func reconcile(zones circles: [ZoneCircle]) throws {
        zones = ZoneSet(circles: circles)
        var next = snapshot
        if !zones.isEmpty {
            var owed = false
            for index in next.unacknowledged.indices {
                (next.unacknowledged[index].points, owed) = Self.strip(
                    next.unacknowledged[index].points, zones: zones, owed: owed)
            }
            next.unacknowledged.removeAll { $0.points.isEmpty }
            let (pending, stillOwed) = Self.strip(next.pending, zones: zones, owed: owed)
            next.pending = pending
            if stillOwed { next.owedBreak = true }
        }
        if let filter = next.filter {
            let clean = filter.state.withoutInterior(zones: circles)
            // Losing the raw fix must not lose its time, or the tracker's older copy would look newer.
            if clean != filter.state { next.filter = FilterCheckpoint(clean, consumedThrough: filter.through) }
        }
        if next != snapshot { try commit(next) }
    }

    /// `points` without those that have no day and those the queue's zones withhold, a break owed from before applied
    /// to the first one kept.
    private func admitted(_ points: [Point], into next: inout Snapshot) -> [Point] {
        let (dated, undatedBreak) = Self.dated(points, owed: false)
        let (kept, owed) = Self.strip(dated, zones: zones, owed: next.owedBreak ?? false)
        next.owedBreak = owed || undatedBreak ? true : nil
        return kept
    }

    private static func strip(_ points: [Point], zones: ZoneSet, owed: Bool) -> (kept: [Point], owed: Bool) {
        // Without zones every point stays, so only a break owed from before can change one.
        if zones.isEmpty {
            guard owed, !points.isEmpty else { return (points, owed) }
            var kept = points
            kept[0].breakBefore = true
            return (kept, false)
        }
        var owed = owed
        var kept: [Point] = []
        for var p in points {
            if zones.withholds(p) {
                owed = true
                continue
            }
            if owed { p.breakBefore = true }
            owed = false
            kept.append(p)
        }
        return (kept, owed)
    }

    /// Persists the points the zone filter released together with the filter state after them, in one save, so a
    /// restart can never find the released points without the point the filter now holds, or the other way round.
    public func append(_ points: [Point], filterState: ZoneFilterState) throws {
        guard points.allSatisfy({ $0.source == .watch }) else { throw WatchBatchQueueError.notAWatchPoint }
        let through = [snapshot.filter?.through, adoptedThrough, filterState.previousRaw?.timestamp.epochMilliseconds]
            .compactMap { $0 }.max()
        // Zones that reached the queue while the caller filtered apply to the checkpoint too. With none here, the
        // state is stored as it is: the queue may not have been reconciled yet, and an anchor must not be lost.
        let clean = zones.isEmpty ? filterState : filterState.withoutInterior(zones: zones.circles)
        let checkpoint = FilterCheckpoint(clean, consumedThrough: through)
        guard !points.isEmpty || snapshot.filter != checkpoint else { return }
        var next = snapshot
        next.pending += admitted(points, into: &next)
        next.filter = checkpoint
        try commitMain(next)
    }

    /// The zone filter state saved with the queue's points, or `stored` (the tracker's own copy) when the queue
    /// has none yet, as in a file from before the checkpoint moved here, or when `stored` holds a later raw fix
    /// than the checkpoint took in (an older build ran after a rollback and kept its held fix only there).
    public func filterState(orStored stored: ZoneFilterState) -> ZoneFilterState {
        let chosen = snapshot.filter?.newer(than: stored) ?? stored
        if chosen != snapshot.filter?.state, let raw = stored.previousRaw?.timestamp.epochMilliseconds {
            adoptedThrough = max(adoptedThrough ?? raw, raw)
        }
        return chosen
    }

    /// The largest encoded body of a new batch: `transferUserInfo` refuses a dictionary that is too large (reported
    /// as 65,536 bytes; the SDK gives no number), and a refused batch holds back every later one.
    static let maxBodyBytes = 48 * 1024
    /// Room for the body's members around its points: the install, the sequence and the names.
    static let bodyOverheadBytes = 128

    /// Moves every pending point into new batches of at most `Contract.maxWatchBatchPoints` and `maxBodyBytes`,
    /// each with the next sequence, persists them and returns them for sending. Points the queue's zones withhold
    /// are left out, also after a `reconcile` that could not be saved.
    @discardableResult
    public func seal() throws -> [WatchBatch] {
        guard !snapshot.pending.isEmpty else { return [] }
        var next = snapshot
        var sealed: [Batch] = []
        let (pending, owed) = Self.strip(next.pending, zones: zones, owed: false)
        if owed { next.owedBreak = true }
        for points in try Self.cut(pending) {
            next.lastSeq += 1
            sealed.append(Batch(seq: next.lastSeq, points: points))
        }
        next.pending = []
        next.unacknowledged += sealed
        try commit(next)
        return sealed.map(batch)
    }

    /// `points` in order, in pieces that each fit in one batch.
    static func cut(_ points: [Point]) throws -> [[Point]] {
        var pieces: [[Point]] = []
        var rest = points[...]
        while !rest.isEmpty {
            let piece = try rest.prefix(batchLength(rest))
            pieces.append(Array(piece))
            rest = rest.dropFirst(piece.count)
        }
        return pieces
    }

    /// How many of the first `points` fit in one batch; at least one.
    private static func batchLength(_ points: ArraySlice<Point>) throws -> Int {
        let encoder = JSONEncoder()
        var bytes = bodyOverheadBytes
        var length = 0
        for point in points.prefix(Contract.maxWatchBatchPoints) {
            // One more for the comma between points.
            bytes += try encoder.encode(point).count + 1
            if length > 0, bytes > maxBodyBytes { break }
            length += 1
        }
        return length
    }

    /// Unacknowledged batches whose transfer is not outstanding (`outstanding` holds the sequences
    /// of the transfers WatchConnectivity still has queued). Send each again. A batch that still holds a point the
    /// queue's zones withhold, because its `reconcile` could not be saved, waits for one that is.
    public func batchesToSend(outstanding: Set<Int>) -> [WatchBatch] {
        snapshot.unacknowledged
            .filter { !outstanding.contains($0.seq) && (zones.isEmpty || !$0.points.contains(where: zones.withholds)) }
            .map(batch)
    }

    /// Deletes every batch at or below `ack.ackedSeq` when the ack is for this install; returns how
    /// many batches were deleted. An ack for another install, or nil, deletes nothing.
    ///
    /// An ack above `lastSeq` cannot be for this counter: an older copy of the queue came back (a restored backup),
    /// so its numbers were used before and the phone would take new points for repeats. The queue goes on as a new
    /// install and deletes nothing. The waiting batches keep their numbers, so one write of the main value is the
    /// whole change; the floor in the next context tells the phone where the new install starts.
    @discardableResult
    public func acknowledge(_ ack: WatchAck?) throws -> Int {
        guard let ack, ack.installID == snapshot.installID else { return 0 }
        guard ack.ackedSeq <= snapshot.lastSeq else {
            var renewed = snapshot
            renewed.installID = newInstallID()
            try commit(renewed)
            return 0
        }
        var next = snapshot
        next.unacknowledged.removeAll { $0.seq <= ack.ackedSeq }
        let removed = snapshot.unacknowledged.count - next.unacknowledged.count
        if removed > 0 { try commit(next) }
        return removed
    }

    /// The watch's floor (DEC-056): every batch at or below it was deleted (acknowledged, or with nothing left to
    /// send), so it is never sent again. Derived, not persisted: batches are sealed in sequence order and none below
    /// the first one still held can come back, so the held batches are always above the floor.
    public var floor: Int { (snapshot.unacknowledged.first?.seq ?? snapshot.lastSeq + 1) - 1 }

    /// The watch's application context for a tracking state, schema 2 with its floor.
    public func context(state: WatchState, includeWaitingPoints: Bool = false) -> WatchContext {
        WatchContext(
            installID: snapshot.installID, state: state, lastSeq: snapshot.lastSeq, ackedSeq: floor,
            waitingPoints: includeWaitingPoints ? unacknowledgedPointCount : nil)
    }

    private func batch(_ stored: Batch) -> WatchBatch {
        WatchBatch(installID: snapshot.installID, seq: stored.seq, points: stored.points)
    }

    /// For a change that leaves every sealed batch as it is (an append): the main value alone is compared and saved,
    /// so the cost does not grow with the batches waiting for the phone (#90).
    private func commitMain(_ next: Snapshot) throws {
        if next.withoutBatches != snapshot.withoutBatches { try persistence.save(try Self.encodeMain(next)) }
        snapshot = next
    }

    /// Writes what changed: new batches, then the main value (only when it changed), then batches a reconcile
    /// changed, then removes acknowledged batches in ascending order, then the high-water mark when the counter moved
    /// and the witness when it or the install changed, before any new batch is returned for sending. A failure part
    /// way leaves the queue in memory as it was; repeating the operation writes the same values again.
    ///
    /// The changed batches go in descending order. The break for points removed at the end of a batch is on a later
    /// batch or in the main value, and once those points are gone nothing shows that it is owed.
    private func commit(_ next: Snapshot) throws {
        let before = Dictionary(uniqueKeysWithValues: snapshot.unacknowledged.map { ($0.seq, $0) })
        let after = Set(next.unacknowledged.map(\.seq))
        for batch in next.unacknowledged where batch.seq > snapshot.lastSeq {
            try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
        }
        if next.withoutBatches != snapshot.withoutBatches { try persistence.save(try Self.encodeMain(next)) }
        for batch in next.unacknowledged.reversed() where batch.seq <= snapshot.lastSeq && before[batch.seq] != batch {
            try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
        }
        for seq in before.keys.sorted() where !after.contains(seq) {
            try persistence.removeBatch(seq: seq)
        }
        if next.lastSeq > snapshot.lastSeq { try persistence.saveHighWater(next.lastSeq) }
        if next.lastSeq > snapshot.lastSeq || next.installID != snapshot.installID { try Self.saveWitness(of: next, persistence) }
        snapshot = next
    }
}
