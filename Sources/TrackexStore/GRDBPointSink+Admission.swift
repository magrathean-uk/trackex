import Foundation
import GRDB
import TrackexCore

extension GRDBPointSink {
    private enum AdmissionLineage: Equatable {
        case legacy
        case managed(identity: String, generation: UInt64)

        init(_ position: HubRecoveryPosition?) {
            if let position { self = .managed(identity: position.identity, generation: position.generation) } else { self = .legacy }
        }
    }

    func admittedPosition(for point: Point, acceptance: HubInputAcceptance?) -> HubRecoveryPosition? {
        guard let acceptance else { return nil }
        if importRun == nil, let cutoff = acceptance.recordedAtOrAfter,
           point.timestamp.storeMilliseconds < HeldBatchRows.firstMillisecond(notBefore: cutoff) { return nil }
        return acceptance.position
    }

    // Separates unproved, pre-cutoff and newly admitted input before zone filtering can synthesize an edge.
    // swiftlint:disable:next function_parameter_count
    func admissionBoundaries(
        in points: [Point], acceptance: HubInputAcceptance?,
        previousRaw: Point?, previousRawPosition: HubRecoveryPosition?,
        held: Point?, heldPosition: HubRecoveryPosition?
    ) -> [Point] {
        var lineage: AdmissionLineage?
        var conflictingStoredState = false
        if previousRaw != nil {
            lineage = AdmissionLineage(previousRawPosition)
        }
        if held != nil {
            let heldLineage = AdmissionLineage(heldPosition)
            if let lineage, lineage != heldLineage { conflictingStoredState = true } else { lineage = heldLineage }
        }

        var result: [Point] = []
        result.reserveCapacity(points.count)
        for var point in points {
            let nextLineage = AdmissionLineage(admittedPosition(for: point, acceptance: acceptance))
            if conflictingStoredState || (lineage != nil && lineage != nextLineage) {
                point.breakBefore = true
            }
            result.append(point)
            lineage = nextLineage
            conflictingStoredState = false
        }
        return result
    }

    func sameStoredFix(_ left: Point?, _ right: Point?) -> Bool {
        guard let left, let right else { return false }
        return left.timestamp.storeMilliseconds == right.timestamp.storeMilliseconds && left.source == right.source
    }

}

extension GRDBPointSink {
    // MARK: Import preview

    /// What committing `points` as one whole stream (`endOfStream`) under `origin` would do now, after the
    /// keys in `seen` (the earlier routes of the same preview) had been stored. It runs the commit's own
    /// deletion, zone, tombstone and duplicate rules in a read transaction and writes nothing: no point,
    /// filter state or pending row. The result's `keys` are the idempotency keys the commit would store, for the caller
    /// to add to `seen` before the next route.
    public func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool = true, excluding seen: Set<StoredPointKey> = []
    ) async throws -> CommitPreview {
        let stream = Self.streamKey(origin)
        let watchInstall: String?
        if case .watch(let batch) = origin { watchInstall = batch.installID.uuidString } else { watchInstall = nil }
        return try await store.writer.read { db in
            let filtered = try self.previewFilters(
                points, stream: stream, endOfStream: endOfStream, isWatch: watchInstall != nil, db)
            var result = filtered.result
            var added: Set<StoredPointKey> = []
            let statement = try db.cachedStatement(sql: """
                SELECT EXISTS (
                    SELECT 1 FROM point WHERE t_ms = ? AND source = ? AND (source != 'watch' OR watch_install IS ?))
                """)
            for p in filtered.kept {
                let key = StoredPointKey(p, watchInstall: watchInstall)
                // The keys in memory first: a repeat needs no read.
                if try seen.contains(key) || added.contains(key)
                    || (watchInstall != nil && seen.contains { $0.isSameFix(asAnotherInstall: key) })
                    || watchInstall.flatMap({ try PointRows.storedByAnotherInstall(p, watchInstall: $0, db) }) != nil
                    || Bool.fetchOne(statement, arguments: [key.milliseconds, key.source.rawValue, key.watchInstall]) == true {
                    result.receipt.duplicates += 1
                } else {
                    added.insert(key)
                    result.keys.append(key)
                }
            }
            result.receipt.stored = result.keys.count
            return result
        }
    }

    /// The preview's run of the commit's filters: its counts of what they drop, and the points they leave.
    private func previewFilters(
        _ points: [Point], stream: String, endOfStream: Bool, isWatch: Bool, _ db: Database
    ) throws -> (result: CommitPreview, kept: [Point]) {
        let checkpoint = try FilterStateRows.checkpoint(stream, db)
        let live = try Self.withoutDeletedFixes(points, db).kept
        let (filtered, filteredState, _) = try zoneFiltered(
            live, from: checkpoint, endOfStream: endOfStream, acrossDeliveries: isWatch, db)
        var state = filteredState
        let dated = Self.withoutImpossibleDates(filtered.points, state: &state, late: false)
        let tombstones = try Tombstone.fetchAll(db)
        let staged = Self.includingPurgedTail(dated, watch: isWatch, state: &state, tombstones: tombstones)
        let kept = try Self.tombstoneFiltered(staged, tombstones: tombstones, db).kept
        var result = CommitPreview()
        result.receipt.droppedInZone = filtered.droppedInZone
        result.receipt.droppedWithoutDate = filtered.points.count - dated.count
        result.receipt.droppedByTombstone = points.count - live.count + staged.count - kept.count
        return (result, kept)
    }

    /// The zones and deletions a commit applies, as they stand now. An import preview captures it before
    /// its dry run; the import's commit compares it with the current one, so a zone edited, a day or area
    /// deleted or an import undone since the preview is never committed under counts the owner did not see.
    /// It is a persisted counter that every such write raises, so an edit that is later reverted still
    /// counts as a change.
    public func rulesRevision() async throws -> StoreRulesRevision {
        try await store.writer.read { db in try Self.rulesRevision(db) }
    }

}

/// A stored point's idempotency key on the phone, including a known Watch install.
public struct StoredPointKey: Sendable, Hashable {
    public var milliseconds: Int64
    public var source: PointSource
    public var watchInstall: String?
    /// Not part of the key: only tells a Watch fix sent again by a new install.
    private let coordinate: Coordinate

    public static func == (left: StoredPointKey, right: StoredPointKey) -> Bool {
        left.milliseconds == right.milliseconds && left.source == right.source && left.watchInstall == right.watchInstall
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(milliseconds)
        hasher.combine(source)
        hasher.combine(watchInstall)
    }

    /// The commit's rule for another install's identical fix (`PointRows.storedByAnotherInstall`).
    func isSameFix(asAnotherInstall other: StoredPointKey) -> Bool {
        source == .watch && other.source == .watch && milliseconds == other.milliseconds
            && watchInstall != other.watchInstall && coordinate == other.coordinate
    }

    public init(_ point: Point, watchInstall: String? = nil) {
        coordinate = point.coordinate
        milliseconds = point.timestamp.storeMilliseconds
        source = point.source
        self.watchInstall = point.source == .watch ? watchInstall : nil
    }
}

/// What one commit would do, from `GRDBPointSink.preview`: its receipt (`stored` counts the points it
/// would add) and the keys of those points.
public struct CommitPreview: Sendable, Hashable {
    public var receipt = PointSinkReceipt()
    public var keys: [StoredPointKey] = []

    public init() {}
}
