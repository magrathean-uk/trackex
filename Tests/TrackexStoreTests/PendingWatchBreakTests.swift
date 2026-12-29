import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// The pending points a map draws, with a break on the first eligible Watch fix after each gap (`WatchPrivacyGapRows`).
/// Synthetic positions only.
@Suite struct PendingWatchBreakTests {
    private let other = UUID()

    /// One stored fix per entry: its second, its Watch install (nil: from before the install was kept) and whether its
    /// upload waits.
    private func insert(_ second: TimeInterval, install: UUID?, pending: Bool = true, _ db: Database) throws {
        let point = makePoint(second, metresNorth: second * 15, source: .watch)
        let id = try #require(try PointRows.insert(point, watchInstall: install?.uuidString, db))
        if pending { try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id]) }
    }

    private func gap(after second: TimeInterval, install: UUID = watchInstall, acknowledged: Bool = false, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO watch_privacy_gap (watch_install, after_ms, pending) VALUES (?, ?, ?)",
            arguments: [install.uuidString, makePoint(second).timestamp.storeMilliseconds, !acknowledged])
    }

    /// The seconds of the points that carry a break, per install (an empty name for none).
    private func breaks(_ points: [Point]) -> [String: [TimeInterval]] {
        Dictionary(grouping: points.filter(\.breakBefore), by: { $0.uploadDeviceID ?? "" })
            .mapValues { $0.map { $0.timestamp.timeIntervalSince(makePoint(0).timestamp) }.sorted() }
    }

    @Test func eachGapBreaksItsOwnInstallsNextEligibleFixInEveryRead() async throws {
        let store = try PhoneStore.inMemory()
        let nextDay: TimeInterval = 86_400
        try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: ZoneCircle(
            centre: makePoint(0, metresNorth: 100 * 15).coordinate, radiusMetres: 100)))
        try await store.writer.write { db in
            for second in [10, 20, 30, 100, 120, nextDay] { try insert(second, install: watchInstall, db) }
            // The same instants from another Watch and from before the install was kept take no break from this one.
            for second in [20, 30] as [TimeInterval] {
                try insert(second, install: other, db)
                try insert(second, install: nil, db)
            }
            try gap(after: 5, db)
            try gap(after: 10, acknowledged: true, db)
            try gap(after: 25, install: other, db)
            // The fix at 100 is inside the zone and the one at 30 was withdrawn, so both gaps move on.
            try gap(after: 20, db)
            try gap(after: 90, db)
            try db.execute(sql: "UPDATE point SET upload_withdrawn = 1 WHERE watch_install = ? AND t_ms = ?",
                           arguments: [watchInstall.uuidString, makePoint(30).timestamp.storeMilliseconds])
            try gap(after: 130, db)
        }
        let mine = watchInstall.uuidString
        #expect(breaks(try await store.pendingPoints()) == [mine: [10, 20, 120, nextDay], other.uuidString: [30]])
        #expect(breaks(try await store.pendingPoints(on: makePoint(0).day)) == [mine: [10, 20, 120], other.uuidString: [30]])
        #expect(breaks(try await store.pendingPoints(on: makePoint(nextDay).day)) == [mine: [nextDay]])
        // Commit order stays, and the newest few carry only their own breaks.
        let all = try await store.pendingPoints()
        for limit in 0...all.count {
            #expect(try await store.recentPendingPoints(limit: limit) == Array(all.suffix(limit)))
        }
    }

    /// The next eligible fix may be uploaded already, so it is not among the pending ones: none of these takes its break.
    @Test func aBreakOnAnUploadedFixDoesNotMoveToAPendingOne() async throws {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            try insert(10, install: watchInstall, pending: false, db)
            try insert(20, install: watchInstall, db)
            try gap(after: 5, db)
        }
        #expect(breaks(try await store.pendingPoints()).isEmpty)
    }

    /// 500 points and ten gaps: one lookup for each gap, one for the zones and one for the gaps, whatever the points.
    @Test func theLookupsDoNotGrowWithThePoints() async throws {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            for index in 0..<500 { try insert(TimeInterval(index), install: watchInstall, db) }
            for index in 0..<10 { try gap(after: TimeInterval(index * 50), db) }
        }
        let statements = Mutex(0)
        let points = try await store.writer.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT \(PointRows.columns) FROM point ORDER BY id")
            db.trace { event in if case .statement = event { statements.withLock { $0 += 1 } } }
            defer { db.trace(options: []) }
            return try WatchPrivacyGapRows.points(rows, db)
        }
        #expect(points.count == 500)
        #expect(breaks(points)[watchInstall.uuidString] == (0..<10).map { TimeInterval($0 * 50 + 1) })
        #expect(statements.withLock { $0 } == 12)
    }
}
