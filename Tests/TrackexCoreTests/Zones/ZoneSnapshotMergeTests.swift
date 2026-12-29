import Foundation
import Testing
@testable import TrackexCore

/// The per-zone merge (DEC-061). Synthetic coordinates only.
@Suite struct ZoneSnapshotMergeTests {
    static let x = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    static let y = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    static func live(_ id: UUID, _ name: String, version: Int, at ms: Int64) -> ZoneRecord {
        ZoneRecord(
            zone: Zone(id: id, name: name, circle: ZoneCircle(centre: Coordinate(latitude: 10, longitude: 20), radiusMetres: 100)),
            version: version, modifiedMs: ms)
    }

    @Test func higherVersionWinsThenLaterTimeThenDeletion() {
        let older = Self.live(Self.x, "a", version: 2, at: 50)
        let newer = Self.live(Self.x, "b", version: 3, at: 10)
        #expect(ZoneSnapshotMerge.wins(newer, over: older))
        let later = Self.live(Self.x, "c", version: 3, at: 11)
        #expect(ZoneSnapshotMerge.wins(later, over: newer))
        let gone = ZoneRecord.tombstone(id: Self.x, version: 3, modifiedMs: 11)
        #expect(ZoneSnapshotMerge.wins(gone, over: later))
        #expect(!ZoneSnapshotMerge.wins(later, over: gone))
    }

    @Test func mergeIsCommutativeAndIdempotent() {
        let a = ZoneSnapshot(records: [Self.live(Self.x, "a", version: 2, at: 5), .tombstone(id: Self.y, version: 4, modifiedMs: 9)])
        let b = ZoneSnapshot(records: [Self.live(Self.x, "b", version: 2, at: 5), Self.live(Self.y, "y", version: 3, at: 20)])
        let ab = ZoneSnapshotMerge.merge(a, b)
        #expect(ab == ZoneSnapshotMerge.merge(b, a))
        #expect(ZoneSnapshotMerge.merge(ab, ab) == ab)
        #expect(ZoneSnapshotMerge.merge(ab, a) == ab)
        #expect(ab.record(Self.y)?.deleted == true)
        #expect(ab.zones.count == 1)
    }

    /// The review's sequence: both phones at the same list; A deletes X, B edits Y twice from its stale list.
    /// Whatever order the writes meet in, X stays deleted and B's edit of Y survives.
    @Test func twoPhonesConvergeWithoutResurrection() {
        let start = ZoneSnapshot(records: [Self.live(Self.x, "x", version: 1, at: 1), Self.live(Self.y, "y", version: 1, at: 1)])
        var phoneA = start
        phoneA.records = phoneA.records.map { $0.id == Self.x ? .tombstone(id: Self.x, version: 2, modifiedMs: 5) : $0 }
        var phoneB = start
        phoneB.records = phoneB.records.map { $0.id == Self.y ? Self.live(Self.y, "y2", version: 2, at: 6) : $0 }
        phoneB.records = phoneB.records.map { $0.id == Self.y ? Self.live(Self.y, "y3", version: 3, at: 7) : $0 }
        let kept = ZoneSnapshotMerge.merge(ZoneSnapshotMerge.merge(start, phoneA), phoneB)
        let other = ZoneSnapshotMerge.merge(ZoneSnapshotMerge.merge(start, phoneB), phoneA)
        #expect(kept == other)
        #expect(kept.record(Self.x)?.deleted == true)
        #expect(kept.zones.map(\.name) == ["y3"])
    }

    /// The merge itself never truncates to the zone limit: the store and the backup refuse the union.
    @Test func aUnionOverTheZoneLimitKeepsEveryRecordOnceInOrder() throws {
        let shared = (0..<99).map { Self.live(UUID(), "s\($0)", version: 1, at: 1) }
        let gone = ZoneRecord.tombstone(id: Self.x, version: 2, modifiedMs: 2)
        let a = ZoneSnapshot(records: shared + [Self.live(UUID(), "a", version: 1, at: 1), gone])
        let b = ZoneSnapshot(records: shared + [Self.live(UUID(), "b", version: 1, at: 1)])
        let merged = ZoneSnapshotMerge.merge(a, b)
        #expect(a.activeZoneCount == 100 && b.activeZoneCount == 100)
        #expect(merged.activeZoneCount == 101)
        #expect(merged.records.count == 102 && merged.record(Self.x) == gone)
        #expect(merged.records.map(\.id.uuidString) == merged.records.map(\.id.uuidString).sorted())
        #expect(merged == ZoneSnapshotMerge.merge(b, a))
    }

    @Test func decodeRefusesAnythingButAWholeSnapshot() throws {
        let snapshot = ZoneSnapshot(records: [Self.live(Self.x, "x", version: 1, at: 1), .tombstone(id: Self.y, version: 2, modifiedMs: 3)])
        #expect(try ZoneSnapshot.decode(snapshot.encoded()) == snapshot)
        #expect(throws: ZoneSnapshotError.unreadable) { try ZoneSnapshot.decode(Data("{\"revision\":3,\"zones\":[]}".utf8)) }
        #expect(throws: ZoneSnapshotError.unreadable) { try ZoneSnapshot.decode(Data("not json".utf8)) }
        var bad = Self.live(Self.x, "x", version: 1, at: 1)
        bad.radiusM = 1
        let damaged = try ZoneSnapshot(records: [bad]).encoded()
        #expect(throws: ZoneSnapshotError.unreadable) { try ZoneSnapshot.decode(damaged) }
        let deletedWithLocation = Data(
            #"""
            {"format":2,"zones":[{
              "deleted":true,"id":"00000000-0000-0000-0000-00000000000A","lat":10,"lon":20,
              "modified_ms":3,"name":"old","radius_m":100,"version":2
            }]}
            """#.utf8)
        #expect(throws: ZoneSnapshotError.unreadable) { try ZoneSnapshot.decode(deletedWithLocation) }
    }
}
