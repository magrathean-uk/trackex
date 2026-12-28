import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// An undo is decided in one transaction and removes the points in blocks after it. The app can be ended between any
/// two of them: nothing of the import may show or be sent from then on, and the next start removes the rest.
/// Synthetic coordinates only.
@Suite struct ImportUndoInterruptionTests {
    private static let clock = TestClock()
    /// Six hub deletes, so three blocks.
    private static let points = track(from: 0, count: 5_500, source: .gpx)
    private static let tracking = track(from: 0, count: 4)

    /// A store with some tracking and one import of `points`; the id of its run.
    private func prepare(_ database: TempDatabase) async throws -> Int64 {
        let store = try database.open(clock: Self.clock)
        _ = try await store.pointSink.commit(Self.tracking, origin: .phone, endOfStream: true)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(Self.points, origin: .gpx(routeID: "a#0"), endOfStream: true)
        let run = try #require(try await store.importRuns().first).id
        try store.close()
        return run
    }

    /// Undoes `run` in a store whose removal stops at key number `key`; returns what was removed first.
    private func cutOff(_ store: PhoneStore, undoing run: Int64, atKey key: Int) async throws -> Int {
        let stop = Self.points[key].timestamp.storeMilliseconds
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER stop BEFORE INSERT ON undone_key WHEN NEW.t_ms = \(stop)
                BEGIN SELECT RAISE(ABORT, 'stopped'); END
                """)
        }
        return try await store.undoImport(run)
    }

    @Test(arguments: [0, 2_500, 5_499])
    func anUndoCutOffBetweenBlocksHidesEverythingAndIsFinishedAtTheNextStart(key: Int) async throws {
        let database = try TempDatabase(), undisturbed = try TempDatabase()
        let run = try await prepare(database)
        try FileManager.default.copyItem(atPath: database.path, toPath: undisturbed.path)
        let removed = key / 2_000 * 2_000

        do {
            let store = try database.open(clock: Self.clock)
            #expect(try await cutOff(store, undoing: run, atKey: key) == removed)
            #expect(try store.rowCount("point") == 4 + 5_500 - removed, "the rest is still stored")
            try store.close()
        }

        let store = try database.open(clock: Self.clock)
        #expect(try await store.pendingPoints().map(\.source) == Array(repeating: .phone, count: 4))
        let hidden = try await store.historyUndoneKeys(on: day1)
        #expect(Set(hidden.map(\.milliseconds)) == Set(Self.points.map(\.timestamp.storeMilliseconds)))
        #expect(hidden.allSatisfy { $0.confirmedAt == nil })
        let undos = try await store.pendingDeletes().map(\.id)
        let days = try await store.historyUndoneDays(confirmedSince: .distantPast)
        #expect(Set(days.map(\.operation)) == Set(undos), "lines and totals are held back for what is still stored too")
        #expect(days.allSatisfy { $0.source == .gpx && $0.confirmedAt == nil })
        #expect(try await store.routeTileDeletionState().hasUnconfirmed)
        #expect(try await store.operations().map(\.localDeleted) == [1_000, 1_000, 1_000, 1_000, 1_000, 500])
        let batch = try #require(try await store.formBatch())
        #expect(try await store.batchPoints(batch.id).allSatisfy { $0.source == .phone })
        #expect(try await store.undoImport(run) == 5_500 - removed)
        #expect(try await store.finishImportUndos() == 0)
        try store.close()

        let other = try undisturbed.open(clock: Self.clock)
        #expect(try await other.undoImport(run) == 5_500)
        _ = try await other.formBatch()
        try other.close()
        let after = try StoreContents.read(at: database.path).rows
        let expected = try StoreContents.read(at: undisturbed.path).rows
        #expect(after == expected)
    }

    @Test func theStartFinishesAnUndoThatTheHubHasAlreadyAnswered() async throws {
        let database = try TempDatabase()
        let run = try await prepare(database)
        do {
            let store = try database.open(clock: Self.clock)
            #expect(try await cutOff(store, undoing: run, atKey: 0) == 0)
            for delete in try await store.pendingDeletes() {
                try await store.markInFlight(delete.id)
                try await store.acknowledgeDelete(delete.id, hubDeleted: 1_000)
            }
            #expect(try await store.importRuns().first?.hubUndo == .pending, "the phone still has points to remove")
            try store.close()
        }
        let store = try database.open(clock: Self.clock)
        #expect(try await store.finishImportUndos() == 5_500)
        #expect(try await store.importRuns().first?.hubUndo == .done)
        #expect(try store.rowCount("undone_key") == 5_500)
        #expect(try await store.historyUndoneKeys(on: day1).allSatisfy { $0.confirmedAt != nil })
    }

    /// Every hub delete of an undo counts from the first transaction, also those whose points are still stored: the map
    /// draws no hub tile until all are confirmed, and a reader of the undone days that has seen the first deletes
    /// has seen the days of the others too.
    @Test(arguments: [0, 2_500])
    func anUndoStillRemovingPointsAlreadyNamesAllItsDaysAndHoldsTheTilesBack(key: Int) async throws {
        let database = try TempDatabase()
        let run = try await prepare(database)
        let store = try database.open(clock: Self.clock)
        #expect(try await cutOff(store, undoing: run, atKey: key) == key / 2_000 * 2_000)
        let deletes = try await store.pendingDeletes().map(\.id)
        try #require(deletes.count == 6)
        for delete in deletes.dropLast() {
            #expect(try await store.routeTileDeletionState().hasUnconfirmed)
            try await store.markInFlight(delete)
            try await store.acknowledgeDelete(delete, hubDeleted: 1_000)
        }
        #expect(try await store.routeTileDeletionState().hasUnconfirmed, "the last delete has no undone keys yet")
        let days = try await store.historyUndoneDays(confirmedSince: .distantPast)
        let later = try await store.historyUndoneDays(confirmedSince: .distantPast, after: deletes[1])
        #expect(Set(days.map(\.operation)) == Set(deletes))
        #expect(Set(days.map(\.day)) == [day1, day2])
        #expect(Set(later.map(\.operation)) == Set(deletes[2...]))
        #expect(days.filter { $0.confirmedAt == nil }.map(\.operation).allSatisfy { $0 == deletes[5] })

        try await store.markInFlight(deletes[5])
        try await store.acknowledgeDelete(deletes[5], hubDeleted: 500)
        #expect(try await store.routeTileDeletionState().hasUnconfirmed == false)
        let confirmed = try await store.historyUndoneDays(confirmedSince: .distantPast)
        #expect(confirmed.count == days.count && confirmed.allSatisfy { $0.confirmedAt != nil })
        // The stopped removal goes on at the next start and changes nothing of it.
        try store.close()
        let reopened = try database.open(clock: Self.clock)
        #expect(try await reopened.finishImportUndos() == 5_500 - key / 2_000 * 2_000)
        #expect(Set(try await reopened.historyUndoneDays(confirmedSince: .distantPast)) == Set(confirmed))
    }

    /// A break set on an undone point that is still stored would queue it behind the delete that names it.
    @Test func anUndonePointStillStoredIsNeverQueuedAgain() async throws {
        let database = try TempDatabase()
        let run = try await prepare(database)
        let store = try database.open(clock: Self.clock)
        #expect(try await cutOff(store, undoing: run, atKey: 0) == 0)
        try await store.writer.write { db in
            let id = try #require(try Int64.fetchOne(
                db, sql: "SELECT id FROM point WHERE import_id = ? AND break_before = 0", arguments: [run]))
            try PhoneStore.markBreak(id, db)
        }
        #expect(try store.rowCount("pending_upload") == 4)
    }

    /// The last point of a track cut off part way waits in the track's filter state, stored nowhere else.
    @Test func anUndoAlsoForgetsThePointAnUnfinishedTrackHeld() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 5, source: .gpx)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(points, origin: .gpx(routeID: "a#0"), endOfStream: false)
        let run = try #require(try await store.importRuns().first)
        #expect(run.pointCount == 4)
        // The stream carries the name of its import, so it is looked up, not named here.
        let stream = try #require(try await store.writer.read { db in
            try String.fetchOne(db, sql: "SELECT stream FROM filter_state WHERE stream LIKE 'gpx:a#0%'")
        })
        #expect(try await store.writer.read { db in try FilterStateRows.load(stream, db) }.held?.timestamp == points[4].timestamp)
        try await store.undoImport(run.id)
        let state = try await store.writer.read { db in try FilterStateRows.load(stream, db) }
        #expect(state.held == nil && state.previousRaw == nil)
    }
}
