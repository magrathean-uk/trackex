import Foundation
import TrackexCore

/// Durable storage for the watch's sync state: one main value and the sealed batches beside it, one value per
/// sequence, so saving a fix never rewrites a sealed batch (#154). Every save replaces its value atomically.
public protocol WatchSyncPersistence: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    /// Every stored batch value by sequence.
    func loadBatches() throws -> [Int: Data]
    func saveBatch(_ data: Data, seq: Int) throws
    /// Removing a batch that is not stored is not an error.
    func removeBatch(seq: Int) throws
}

/// One file for the main value and a directory beside it (`<name>.batches/<seq>.json`), each written atomically.
/// On the watch they stay readable after first unlock, so background launches can append points while the watch
/// is locked.
public struct FileWatchSyncPersistence: WatchSyncPersistence {
    private let url: URL

    public init(url: URL) { self.url = url }

    var batchDirectory: URL { url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".batches") }

    public func load() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func save(_ data: Data) throws {
        try Self.write(data, to: url)
    }

    public func loadBatches() throws -> [Int: Data] {
        guard FileManager.default.fileExists(atPath: batchDirectory.path) else { return [:] }
        var batches: [Int: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: batchDirectory, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" {
            // An atomic write's temporary file, or anything else, is not a batch.
            guard let seq = Int(file.deletingPathExtension().lastPathComponent) else { continue }
            batches[seq] = try Data(contentsOf: file)
        }
        return batches
    }

    public func saveBatch(_ data: Data, seq: Int) throws {
        try Self.write(data, to: batchDirectory.appendingPathComponent("\(seq).json"))
    }

    public func removeBatch(seq: Int) throws {
        let file = batchDirectory.appendingPathComponent("\(seq).json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }

    private static func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS) || os(watchOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }
}

public enum WatchBatchQueueError: Error, Equatable {
    /// Only points with source `watch` enter the queue.
    case notAWatchPoint
}

/// The watch side of interface 7. Every point is persisted until the phone acknowledges its batch;
/// `installID` is created and persisted at first launch; `seq` is persisted before a batch is
/// returned for sending and is never reused. Every mutation is saved before it takes effect, so a
/// failed save throws and leaves the queue in memory as it was (see `commit` for what is then on disk).
///
/// Storage (#154): the main value holds the install, `lastSeq`, the pending points and the filter checkpoint;
/// each sealed batch is its own value, written once when sealed and removed when acknowledged. A seal writes its
/// batches before the main value that moves `lastSeq` past them, so a batch above `lastSeq` was never returned and
/// is discarded on open; an acknowledgement removes batches in ascending order, so those left are always the ones
/// above the floor. A main value from before (build 14 and earlier) lists its batches inline: opening it writes
/// each one out, then the main value without them, and an interrupted migration simply runs again.
public actor WatchBatchQueue {
    private struct Snapshot: Codable, Equatable {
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
        /// A queued point a zone covers was removed after the last point kept: the next point appended starts a
        /// new segment. Absent (false) from files written before it existed.
        var owedBreak: Bool?
    }

    /// `ZoneFilterState` as stored, with the latest raw fix time it has taken in.
    private struct FilterCheckpoint: Codable, Equatable {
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

        /// The tracker's own copy (`stored`) or this checkpoint, whichever is newer. The queue's checkpoint is
        /// written first, so normally the tracker's copy is equal or a write behind it. An older build (build 12)
        /// keeps its filter state only in the tracker's file and leaves this checkpoint untouched when it releases
        /// nothing: a stored raw fix later than every fix this checkpoint took in means that build ran since, and
        /// its state (with the fix it holds) wins.
        func newer(than stored: ZoneFilterState) -> ZoneFilterState {
            guard let storedRaw = stored.previousRaw?.timestamp.epochMilliseconds else { return state }
            let through = consumedThrough ?? previousRaw?.timestamp.epochMilliseconds
            guard let through else { return stored }
            return storedRaw > through ? stored : state
        }
    }

    private struct Batch: Codable, Equatable {
        var seq: Int
        var points: [Point]
    }

    private let persistence: any WatchSyncPersistence
    private var snapshot: Snapshot
    /// The zones the queue last reconciled against (`reconcile`); every append drops the points they cover.
    private var zones = ZoneSet(circles: [])
    /// The zone filter checkpoint the queue file held when it was opened; nil for a file without one.
    private nonisolated let openedCheckpoint: FilterCheckpoint?
    /// The latest raw fix time of a tracker state that won over this queue's checkpoint (`filterState(orStored:)`);
    /// the next checkpoint records it, so a `finish` straight after cannot look older than that state.
    private var adoptedThrough: Int64?

    /// Loads the persisted state, or creates and saves a new install at first launch.
    public init(persistence: any WatchSyncPersistence, newInstallID: @Sendable () -> UUID = { UUID() }) throws {
        self.persistence = persistence
        if let data = try persistence.load() {
            snapshot = try Self.open(try JSONDecoder().decode(Snapshot.self, from: data), persistence)
        } else {
            let fresh = Snapshot(installID: newInstallID(), lastSeq: 0, pending: [], unacknowledged: [])
            try persistence.save(try Self.encodeMain(fresh))
            snapshot = fresh
        }
        openedCheckpoint = snapshot.filter
    }

    /// The stored batches joined to the main value: batches the main value still lists inline (an older layout)
    /// are written out first, and a batch above `lastSeq` (from a seal that never completed) is discarded.
    private static func open(_ main: Snapshot, _ persistence: any WatchSyncPersistence) throws -> Snapshot {
        var byKey: [Int: Batch] = [:]
        for (seq, data) in try persistence.loadBatches() {
            guard seq <= main.lastSeq else {
                try persistence.removeBatch(seq: seq)
                continue
            }
            byKey[seq] = try JSONDecoder().decode(Batch.self, from: data)
        }
        if !main.unacknowledged.isEmpty {
            // The inline list is the truth for its sequences; a batch only stored separately (written by this layout
            // before a rollback) stays as well, and at worst the phone sees it again as a repeat.
            for batch in main.unacknowledged {
                try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
                byKey[batch.seq] = batch
            }
            try persistence.save(try encodeMain(main))
        }
        var opened = main
        opened.unacknowledged = byKey.keys.sorted().compactMap { byKey[$0] }
        return opened
    }

    /// The main value: everything but the sealed batches.
    private static func encodeMain(_ snapshot: Snapshot) throws -> Data {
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
        try commit(next)
    }

    /// Removes every queued point the zones cover (round 2 review): from the pending points and from each sealed
    /// batch that keeps at least one point, so no sequence is lost or reused. The next point kept after a removed
    /// one carries `breakBefore`; when none follows yet, the next point appended does. A sealed batch the zones
    /// cover entirely stays as it is: a batch cannot be empty, and the phone, whose zones these are, drops its
    /// points on commit. Later appends drop covered points as well, so points the tracker filtered with older
    /// zones while this ran never enter the queue. The filter checkpoint loses an interior anchor, also that of a
    /// zone since removed. The tracker calls it before every seal and on every zone change.
    public func reconcile(zones circles: [ZoneCircle]) throws {
        zones = ZoneSet(circles: circles)
        var next = snapshot
        var owed = false
        for index in next.unacknowledged.indices {
            let (kept, stillOwed) = Self.strip(next.unacknowledged[index].points, zones: zones, owed: owed)
            guard !kept.isEmpty else {
                // Left whole (see above); the batch after it still starts a new segment.
                owed = true
                continue
            }
            next.unacknowledged[index].points = kept
            owed = stillOwed
        }
        let (pending, stillOwed) = Self.strip(next.pending, zones: zones, owed: owed)
        next.pending = pending
        if stillOwed { next.owedBreak = true }
        if let filter = next.filter {
            next.filter = FilterCheckpoint(filter.state.withoutInterior(zones: circles), consumedThrough: filter.consumedThrough)
        }
        if next != snapshot { try commit(next) }
    }

    /// `points` without those the queue's zones cover, a break owed from before applied to the first one kept.
    private func admitted(_ points: [Point], into next: inout Snapshot) -> [Point] {
        let (kept, owed) = Self.strip(points, zones: zones, owed: next.owedBreak ?? false)
        next.owedBreak = owed ? true : nil
        return kept
    }

    private static func strip(_ points: [Point], zones: ZoneSet, owed: Bool) -> (kept: [Point], owed: Bool) {
        var owed = owed
        var kept: [Point] = []
        for var p in points {
            if !zones.isEmpty, zones.contains(p) {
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
        let through = [snapshot.filter?.consumedThrough, adoptedThrough, filterState.previousRaw?.timestamp.epochMilliseconds]
            .compactMap { $0 }.max()
        let checkpoint = FilterCheckpoint(filterState, consumedThrough: through)
        guard !points.isEmpty || snapshot.filter != checkpoint else { return }
        var next = snapshot
        next.pending += admitted(points, into: &next)
        next.filter = checkpoint
        try commit(next)
    }

    /// The zone filter state saved with the queue's points, or `stored` (the tracker's own copy) when the queue
    /// has none yet, as in a file from before the checkpoint moved here, or when `stored` holds a later raw fix
    /// than the checkpoint took in (an older build ran after a rollback and kept its held fix only there).
    public func filterState(orStored stored: ZoneFilterState) -> ZoneFilterState {
        guard let filter = snapshot.filter else { return stored }
        let chosen = filter.newer(than: stored)
        if chosen != filter.state, let raw = stored.previousRaw?.timestamp.epochMilliseconds {
            adoptedThrough = max(adoptedThrough ?? raw, raw)
        }
        return chosen
    }

    /// The largest encoded body of a new batch: `transferUserInfo` refuses a dictionary that is too large (reported
    /// as 65,536 bytes; the SDK gives no number), and a refused batch holds back every later one.
    static let maxBodyBytes = 48 * 1024
    /// Room for the body's members around its points: the install, the sequence and the names.
    private static let bodyOverheadBytes = 128

    /// Moves every pending point into new batches of at most `Contract.maxWatchBatchPoints` and `maxBodyBytes`,
    /// each with the next sequence, persists them and returns them for sending.
    @discardableResult
    public func seal() throws -> [WatchBatch] {
        guard !snapshot.pending.isEmpty else { return [] }
        var next = snapshot
        var sealed: [Batch] = []
        var rest = next.pending[...]
        while !rest.isEmpty {
            next.lastSeq += 1
            let chunk = try rest.prefix(Self.batchLength(rest))
            sealed.append(Batch(seq: next.lastSeq, points: Array(chunk)))
            rest = rest.dropFirst(chunk.count)
        }
        next.pending = []
        next.unacknowledged += sealed
        try commit(next)
        return sealed.map(batch)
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
    /// of the transfers WatchConnectivity still has queued). Send each again.
    public func batchesToSend(outstanding: Set<Int>) -> [WatchBatch] {
        snapshot.unacknowledged.filter { !outstanding.contains($0.seq) }.map(batch)
    }

    /// Deletes every batch at or below `ack.ackedSeq` when the ack is for this install; returns how
    /// many batches were deleted. An ack for another install, or nil, deletes nothing.
    @discardableResult
    public func acknowledge(_ ack: WatchAck?) throws -> Int {
        guard let ack, ack.installID == snapshot.installID else { return 0 }
        var next = snapshot
        next.unacknowledged.removeAll { $0.seq <= ack.ackedSeq }
        let removed = snapshot.unacknowledged.count - next.unacknowledged.count
        if removed > 0 { try commit(next) }
        return removed
    }

    /// The watch's floor (DEC-056): every batch at or below it was acknowledged and deleted, so it is never sent
    /// again. Derived, not persisted: batches are sealed in sequence order and an ack deletes only at or below
    /// itself, so the unacknowledged batches are always the ones above the floor.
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

    /// Writes what changed: new batches, then the main value (only when it changed), then batches a reconcile
    /// changed, then removes acknowledged batches in ascending order. A failure part way leaves the queue in memory
    /// as it was; repeating the operation writes the same values again.
    private func commit(_ next: Snapshot) throws {
        let before = Dictionary(uniqueKeysWithValues: snapshot.unacknowledged.map { ($0.seq, $0) })
        let after = Set(next.unacknowledged.map(\.seq))
        for batch in next.unacknowledged where batch.seq > snapshot.lastSeq {
            try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
        }
        if next.withoutBatches != snapshot.withoutBatches { try persistence.save(try Self.encodeMain(next)) }
        for batch in next.unacknowledged where batch.seq <= snapshot.lastSeq && before[batch.seq] != batch {
            try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
        }
        for seq in before.keys.sorted() where !after.contains(seq) {
            try persistence.removeBatch(seq: seq)
        }
        snapshot = next
    }
}
