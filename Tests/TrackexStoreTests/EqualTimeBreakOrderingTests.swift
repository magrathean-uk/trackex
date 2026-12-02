import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct EqualTimeBreakOrderingTests {
    private let circle = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 100)

    private func add(_ point: Point, _ install: String, _ db: Database, withdrawn: Bool = false) throws -> Int64 {
        let inserted = try PointRows.insert(point, watchInstall: install, db)
        let id = try #require(inserted)
        try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
        if withdrawn { try db.execute(sql: "UPDATE point SET upload_withdrawn = 1 WHERE id = ?", arguments: [id]) }
        return id
    }

    @Test(arguments: [false, true])
    func lateEdgesCheckTiedSuccessors(reverse: Bool) async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: circle))
        let first = makePoint(0, metresNorth: 0, source: .watch)
        let near = makePoint(10, metresNorth: 0, source: .watch)
        let far = makePoint(10, metresNorth: 1000, source: .watch)
        try await store.writer.write { db in
            _ = try add(first, "X", db)
            for (p, id) in reverse ? [(far, "B"), (near, "A")] : [(near, "A"), (far, "B")] { _ = try add(p, id, db) }
            try GRDBPointSink.breakLateEdges([first], watchInstall: "X", db)
            let flags = try Bool.fetchAll(db, sql: "SELECT break_before FROM point WHERE watch_install = 'B'")
            #expect(flags == [true])
        }
    }

    @Test func lateEdgeDoesNotRequeueCoveredAcknowledgedWatchPoint() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: circle))
        let first = makePoint(0, metresNorth: 0, source: .watch)
        try await store.writer.write { db in
            _ = try add(first, "X", db)
            let covered = try add(makePoint(0, metresNorth: 500, source: .watch), "B", db)
            _ = try add(makePoint(30, metresNorth: 0, source: .watch), "C", db)
            try db.execute(sql: "DELETE FROM pending_upload WHERE point_id = ?", arguments: [covered])
            try GRDBPointSink.breakLateEdges([first], watchInstall: "X", db)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_upload WHERE point_id = ?", arguments: [covered]) == 0)
            #expect(try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE watch_install = 'C'") == true)
        }
    }

    @Test func tombstoneDoesNotRequeueCoveredAcknowledgedWatchPoint() async throws {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: circle))
        try await store.writer.write { db in
            _ = try add(makePoint(0, source: .watch), "X", db)
            let covered = try add(makePoint(10, metresNorth: 500, source: .watch), "B", db)
            _ = try add(makePoint(30, metresNorth: 1000, source: .watch), "C", db)
            try db.execute(sql: "DELETE FROM pending_upload WHERE point_id = ?", arguments: [covered])
            var state = ZoneFilterState()
            try GRDBPointSink.breakAfter(makePoint(10, source: .watch), state: &state, db)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_upload WHERE point_id = ?", arguments: [covered]) == 0)
            #expect(try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE watch_install = 'C'") == true)
        }
    }

    @Test(arguments: [false, true])
    func tombstoneMarksAllTiedSuccessors(reverse: Bool) async throws {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            _ = try add(makePoint(0, source: .watch), "P", db)
            let next = makePoint(20, source: .watch)
            for id in reverse ? ["B", "A"] : ["A", "B"] { _ = try add(next, id, db) }
            var state = ZoneFilterState()
            try GRDBPointSink.breakAfter(makePoint(10, source: .watch), state: &state, db)
            let count = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM point WHERE t_ms = ? AND break_before = 1",
                arguments: [next.timestamp.storeMilliseconds])
            #expect(count == 2)
        }
    }

    @Test func tombstoneWithOnlySameTimePredecessorMarksFollowingFix() async throws {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            _ = try add(makePoint(10, source: .watch), "A", db)
            _ = try add(makePoint(20, source: .watch), "B", db)
            var state = ZoneFilterState()
            try GRDBPointSink.breakAfter(makePoint(10, source: .watch), state: &state, db)
            #expect(try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE watch_install = 'B'") == true)
        }
    }

    @Test(arguments: [false, true])
    func withdrawnBreakMarksAllTiedSuccessors(reverse: Bool) async throws {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            let hidden = try add(makePoint(0, source: .watch), "X", db, withdrawn: true)
            let next = makePoint(10, source: .watch)
            for id in reverse ? ["B", "A"] : ["A", "B"] { _ = try add(next, id, db) }
            try PhoneStore.markBreak(hidden, db)
            let count = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM point WHERE t_ms = ? AND break_before = 1",
                arguments: [next.timestamp.storeMilliseconds])
            #expect(count == 2)
        }
    }

    @Test(arguments: [false, true])
    func terminalCoveredTieOwesEveryInstall(reverse: Bool) async throws {
        let store = try PhoneStore.inMemory()
        let inside = makePoint(0, metresNorth: 500, source: .watch)
        try await store.writer.write { db in
            for id in reverse ? ["B", "A"] : ["A", "B"] { _ = try add(inside, id, db) }
            let unrelated = ZoneFilterState(previousRaw: makePoint(30, source: .watch))
            try FilterStateRows.save(unrelated, stream: "watch:C", db)
            try ZoneCoverage.withdrawUploads(inside: [circle], db)
            #expect(try FilterStateRows.load("watch:A", db).previousRawInside)
            #expect(try FilterStateRows.load("watch:B", db).previousRawInside)
            #expect(try FilterStateRows.load("watch:C", db) == unrelated)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_upload") == 0)
        }
    }
    @Test(arguments: [false, true])
    func coveredAndOutsideTieAlsoBreaksFollowingRow(reverse: Bool) async throws {
        let store = try PhoneStore.inMemory()
        let inside = makePoint(0, metresNorth: 500, source: .watch)
        let outside = makePoint(0, metresNorth: 0, source: .watch)
        let later = makePoint(10, metresNorth: 0, source: .watch)
        try await store.writer.write { db in
            let group = reverse ? [(outside, "B"), (inside, "A")] : [(inside, "A"), (outside, "B")]
            for (point, id) in group { _ = try add(point, id, db) }
            _ = try add(later, "C", db)
            try ZoneCoverage.withdrawUploads(inside: [circle], db)
            #expect(try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE watch_install = 'B'") == true)
            #expect(try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE watch_install = 'C'") == true)
            let pending = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM pending_upload u JOIN point p ON p.id = u.point_id WHERE p.watch_install = 'A'
                """)
            #expect(pending == 0)
        }
    }

}
