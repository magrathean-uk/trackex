import Foundation
import Testing
@testable import TrackexCore

/// The launch restore rule (DEC-055). Synthetic coordinates only.
@Suite struct ZoneSnapshotMergeTests {
    @Test(arguments: [
        (local: 0, remote: nil as Int?, expected: ZoneSnapshotMerge.Action.none),
        (local: 3, remote: nil, expected: .writeLocal),
        (local: 0, remote: 4, expected: .adoptRemote),
        (local: 2, remote: 5, expected: .adoptRemote),
        (local: 5, remote: 2, expected: .writeLocal),
        (local: 4, remote: 4, expected: .none),
        (local: 0, remote: 0, expected: .none)
    ])
    func mergeRuleTable(local: Int, remote: Int?, expected: ZoneSnapshotMerge.Action) {
        #expect(ZoneSnapshotMerge.merge(local: local, remote: remote) == expected)
    }

    @Test func aDeletedZoneIsNotResurrectedByAnOlderSnapshot() {
        let kept = Zone(id: UUID(), name: "A", circle: ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 100))
        let deleted = Zone(id: UUID(), name: "B", circle: ZoneCircle(centre: Coordinate(latitude: 11, longitude: -31), radiusMetres: 100))
        let older = ZoneSnapshot(revision: 2, zones: [kept, deleted])
        let local = ZoneSnapshot(revision: 3, zones: [kept])
        #expect(ZoneSnapshotMerge.merge(local: local.revision, remote: older.revision) == .writeLocal)
    }

    @Test func snapshotRoundTripsAndRefusesANegativeRevision() throws {
        let zone = Zone(id: UUID(), name: "Z", circle: ZoneCircle(centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 75))
        let snapshot = ZoneSnapshot(revision: 7, zones: [zone])
        let decoded = try ZoneSnapshot.decode(snapshot.encoded())
        #expect(decoded == snapshot && decoded.zones == [zone])
        let negative = Data(#"{"revision":-1,"zones":[]}"#.utf8)
        #expect(throws: DecodingError.self) { try ZoneSnapshot.decode(negative) }
    }
}
