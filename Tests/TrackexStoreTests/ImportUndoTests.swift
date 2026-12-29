import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Import runs and their undo (IMP-12, DEC-058): an undo removes exactly that import's points at once,
/// keeps their keys as tombstones, and queues the hub delete of those keys behind earlier operations.
/// Synthetic coordinates only.
@Suite struct ImportUndoTests {
    /// Tracking, gpx import A, gpx import B and a Health import, all on day 1.
    private struct Scene {
        let store: PhoneStore
        let tracking: [Point]
        let a: [Point]
        let b: [Point]
        let health: [Point]
    }

    private func scene(_ store: PhoneStore) async throws -> Scene {
        let s = Scene(
            store: store, tracking: track(from: 0, count: 8),
            a: track(from: 1_000, count: 12, source: .gpx), b: track(from: 2_000, count: 5, source: .gpx),
            health: track(from: 1_000, count: 7, source: .health))
        _ = try await store.pointSink.commit(s.tracking, origin: .phone, endOfStream: true)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx").commit(s.a, origin: .gpx(routeID: "a#0"), endOfStream: true)
        _ = try await store.pointSink.importing(.gpx, title: "b.gpx").commit(s.b, origin: .gpx(routeID: "b#0"), endOfStream: true)
        _ = try await store.pointSink.importing(.health, title: "Health workouts")
            .commit(s.health, origin: .health(routeID: "r1"), endOfStream: true)
        return s
    }

    private func keys(_ store: PhoneStore, source: PointSource) throws -> [Int64] {
        try store.writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT t_ms FROM point WHERE source = ? ORDER BY t_ms", arguments: [source.rawValue])
        }
    }

    private func ms(_ points: [Point]) -> [Int64] { points.map(\.timestamp.storeMilliseconds) }

    @Test func runsAreRecordedPerImportWithTheirDays() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await scene(store)
        let runs = try await store.importRuns()
        #expect(runs.map(\.title) == ["Health workouts", "b.gpx", "a.gpx"])
        #expect(runs.map(\.pointCount) == [7, 5, 12])
        #expect(runs.allSatisfy { $0.firstDay == day1 && $0.lastDay == day1 && $0.undone == nil && $0.hubUndo == nil })
        // Tracking points belong to no import.
        let untagged = try await store.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM point WHERE import_id IS NULL") ?? 0
        }
        #expect(untagged == 8)
    }

    @Test func aRunSpansTheDaysItStoredAndOnlyATaggedCommitMakesOne() async throws {
        let store = try PhoneStore.inMemory()
        let day: TimeInterval = 86_400
        // Four local days, out of order, the last two of the delivery stored before.
        let points = [2, 0, 3, 1].map { makePoint(Double($0) * day, metresNorth: Double($0) * 15, source: .gpx) }
        _ = try await store.pointSink.commit(Array(points[2...]), origin: .gpx(routeID: "x#0"), endOfStream: true)
        #expect(try await store.importRuns().isEmpty)

        let sink = store.pointSink.importing(.gpx, title: "a.gpx")
        #expect(try await sink.commit([], origin: .gpx(routeID: "a#0"), endOfStream: true).stored == 0)
        let repeated = try await sink.commit(Array(points[2...]), origin: .gpx(routeID: "a#0"), endOfStream: true)
        #expect(repeated.stored == 0 && repeated.duplicates == 2)
        #expect(try await store.importRuns().isEmpty)

        #expect(try await sink.commit(points, origin: .gpx(routeID: "a#0"), endOfStream: true).stored == 2)
        var run = try #require(try await store.importRuns().first)
        #expect(run.firstDay == LocalDay("2026-03-01") && run.lastDay == LocalDay("2026-03-03") && run.pointCount == 2)
        let later = [6, 4].map { makePoint(Double($0) * day, metresNorth: Double($0) * 15, source: .gpx) }
        #expect(try await sink.commit(later, origin: .gpx(routeID: "a#1"), endOfStream: true).stored == 2)
        run = try #require(try await store.importRuns().first)
        #expect(run.firstDay == LocalDay("2026-03-01") && run.lastDay == LocalDay("2026-03-07") && run.pointCount == 4)

        let id = run.id
        let (keys, stamped, pending) = try await store.writer.read { db in
            (try Int64.fetchAll(db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ? ORDER BY t_ms", arguments: [id]),
             try Int64.fetchAll(db, sql: "SELECT t_ms FROM point WHERE import_id = ? ORDER BY t_ms", arguments: [id]),
             try Int64.fetchAll(db, sql: "SELECT point_id FROM pending_upload ORDER BY point_id"))
        }
        #expect(keys == ms([points[1], points[0], later[1], later[0]]))
        #expect(stamped == keys)
        #expect(pending.count == 6, "every stored point waits for upload, tagged or not")
    }

    @Test func undoRemovesOnlyThatImportsPointsAndQueuesTheKeys() async throws {
        let store = try PhoneStore.inMemory()
        let s = try await scene(store)
        let runA = try #require(try await store.importRuns().first { $0.title == "a.gpx" })

        #expect(try await store.undoImport(runA.id) == 12)

        #expect(try keys(store, source: .phone) == ms(s.tracking))
        #expect(try keys(store, source: .gpx) == ms(s.b))
        #expect(try keys(store, source: .health) == ms(s.health))
        // A's pending rows went with its points; the others still wait for upload.
        #expect(try store.rowCount("pending_upload") == 8 + 5 + 7)
        let operations = try await store.operations()
        #expect(operations.map(\.kind) == [.undoImport(runA.id)])
        #expect(operations.first?.localDeleted == 12)
        let named = try #require(try await store.undoKeys(operation: operations[0].id))
        #expect(named.source == .gpx)
        #expect(named.timestamps.map(\.storeMilliseconds) == ms(s.a))
        let after = try await store.importRuns()
        #expect(after.first { $0.id == runA.id }?.hubUndo == .pending)
        #expect(after.filter { $0.id != runA.id }.allSatisfy { $0.undone == nil })

        // A second undo of the same import does nothing more.
        #expect(try await store.undoImport(runA.id) == 0)
        #expect(try await store.operations().count == 1)
    }

    @Test func undoneKeysAreDroppedOnReimportAndInThePreview() async throws {
        let store = try PhoneStore.inMemory()
        let s = try await scene(store)
        let runA = try #require(try await store.importRuns().first { $0.title == "a.gpx" })
        try await store.undoImport(runA.id)

        let preview = try await store.pointSink.preview(s.a, origin: .gpx(routeID: "a2#0"))
        #expect(preview.receipt.droppedByTombstone == 12)
        #expect(preview.receipt.stored == 0)
        let receipt = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(s.a, origin: .gpx(routeID: "a2#0"), endOfStream: true)
        #expect(receipt == preview.receipt)
        #expect(try keys(store, source: .gpx) == ms(s.b))
    }

    @Test func aLargeImportIsUndoneInRequestsOfAtMostOneThousandKeys() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 2_500, source: .gpx)
        _ = try await store.pointSink.importing(.gpx, title: "big.gpx").commit(points, origin: .gpx(routeID: "big#0"), endOfStream: true)
        let run = try #require(try await store.importRuns().first)
        #expect(try await store.undoImport(run.id) == 2_500)
        let operations = try await store.operations()
        #expect(operations.map(\.localDeleted) == [1_000, 1_000, 500])
        var all: [Int64] = []
        for operation in operations {
            all += try #require(try await store.undoKeys(operation: operation.id)).timestamps.map(\.storeMilliseconds)
        }
        #expect(all == ms(points))
    }

    @Test func undoEmptiesQueuedBatchesButLeavesABatchInFlightAhead() async throws {
        let store = try PhoneStore.inMemory()
        let a = track(from: 0, count: 6, source: .gpx)
        let b = track(from: 1_000, count: 4, source: .gpx)
        let sinkA = store.pointSink.importing(.gpx, title: "a.gpx")
        _ = try await sinkA.commit(a, origin: .gpx(routeID: "a#0"), endOfStream: true)
        let inFlight = try #require(try await store.formBatch(limit: 3))
        try await store.markInFlight(inFlight.id)
        let queued = try #require(try await store.formBatch(limit: 3))
        _ = try await store.pointSink.importing(.gpx, title: "b.gpx").commit(b, origin: .gpx(routeID: "b#0"), endOfStream: true)
        let runA = try #require(try await store.importRuns().first { $0.title == "a.gpx" })

        try await store.undoImport(runA.id)

        // The queued batch held only A's points and is gone; the batch in flight stays ahead of the delete.
        let operations = try await store.operations()
        #expect(!operations.contains { $0.id == queued.id })
        #expect(operations.map(\.kind) == [.batch, .undoImport(runA.id)])
        #expect(operations.first?.id == inFlight.id)
        #expect(try await store.batchPoints(inFlight.id).isEmpty)
        // B's points still wait, never in a batch formed before the undo.
        #expect(try await store.pendingPoints().map(\.timestamp.storeMilliseconds) == ms(b))
        // An import undone while its sink is still held stores nothing more under it.
        await #expect(throws: StoreError.importUndone) {
            _ = try await sinkA.commit(track(from: 5_000, count: 2, source: .gpx), origin: .gpx(routeID: "a#1"), endOfStream: true)
        }
    }

    @Test func undoStateFollowsTheHubDelete() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await scene(store)
        let runs = try await store.importRuns()
        let runA = try #require(runs.first { $0.title == "a.gpx" })
        let runB = try #require(runs.first { $0.title == "b.gpx" })
        try await store.undoImport(runA.id)
        try await store.undoImport(runB.id)
        let ops = try await store.operations()
        try await store.markInFlight(ops[0].id)
        try await store.acknowledgeDelete(ops[0].id, hubDeleted: 12)
        try await store.markInFlight(ops[1].id)
        try await store.quarantine(ops[1].id, errorCode: "invalid_body")
        let after = try await store.importRuns()
        #expect(after.first { $0.id == runA.id }?.hubUndo == .done)
        #expect(after.first { $0.id == runB.id }?.hubUndo == .refused("invalid_body"))
    }

    @Test func revisionChangesOnEveryEditEvenWhenReverted() async throws {
        let store = try PhoneStore.inMemory()
        var zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(
            centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50))
        try await store.zoneStore.save(zone)
        let first = try await store.pointSink.rulesRevision()
        zone.circle.radiusMetres = 80
        try await store.zoneStore.save(zone)
        zone.circle.radiusMetres = 50
        try await store.zoneStore.save(zone)
        let reverted = try await store.pointSink.rulesRevision()
        #expect(reverted != first)
        try await store.zoneStore.remove(id: zone.id)
        try await store.zoneStore.save(zone)
        #expect(try await store.pointSink.rulesRevision() != reverted)

        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(track(from: 0, count: 3, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
        let beforeUndo = try await store.pointSink.rulesRevision()
        try await store.undoImport(try #require(try await store.importRuns().first).id)
        #expect(try await store.pointSink.rulesRevision() != beforeUndo)
    }

    @Test func theRevisionSurvivesAReopen() async throws {
        let db = try TempDatabase()
        let revision: StoreRulesRevision
        do {
            let store = try db.open()
            try await store.zoneStore.save(Zone(id: UUID(), name: "Home", circle: ZoneCircle(
                centre: Coordinate(latitude: north(300), longitude: baseLon), radiusMetres: 50)))
            revision = try await store.pointSink.rulesRevision()
        }
        let reopened = try db.open()
        #expect(try await reopened.pointSink.rulesRevision() == revision)
        #expect(revision != StoreRulesRevision(value: 0))
    }
}

/// DEC-060: the hub undo names every key a run stored and carries the run's token; upload batches carry the
/// token of each import point; a batch read for upload after an undo leaves the undone points out.
@Suite struct ImportUndoRunKeyTests {
    private func token(_ store: PhoneStore, title: String) async throws -> String {
        try #require(try await store.writer.read { db in
            try String.fetchOne(db, sql: "SELECT token FROM import_run WHERE title = ?", arguments: [title])
        })
    }

    @Test func undoNamesEveryKeyTheRunStoredEvenAfterADayDeletionRemovedSome() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 3, source: .gpx) + track(from: 86_400, count: 3, startMetres: 200, source: .gpx)
        #expect(points[0].day != points[3].day)
        let receipt = try await store.pointSink.importing(.gpx, title: "two-days.gpx")
            .commit(points, origin: .gpx(routeID: "t#0"), endOfStream: true)
        #expect(receipt.stored == 6)
        let run = try #require(try await store.importRuns().first)
        _ = try await store.deleteLocally(.day(points[0].day))

        #expect(try await store.undoImport(run.id) == 3, "the day deletion already removed the other three")
        let undo = try #require(try await store.operations().first { operation in
            if case .undoImport = operation.kind { return true }
            return false
        })
        let keys = try #require(try await store.undoKeys(operation: undo.id))
        #expect(keys.source == .gpx)
        #expect(keys.run == (try await token(store, title: "two-days.gpx")))
        #expect(keys.timestamps.map(\.storeMilliseconds) == points.map(\.timestamp.storeMilliseconds))
    }

    @Test func uploadBatchesCarryTheRunTokenOfImportPointsOnly() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 4), origin: .phone, endOfStream: true)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(track(from: 1_000, count: 5, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
        _ = try await store.pointSink.importing(.health, title: "Health")
            .commit(track(from: 2_000, count: 3, source: .health), origin: .health(routeID: "r1"), endOfStream: true)
        let batch = try #require(try await store.formBatch())
        let points = try await store.batchPoints(batch.id)
        #expect(points.count == 12)
        #expect(points.filter { $0.source == .phone }.allSatisfy { $0.importRun == nil })
        let gpxToken = try await token(store, title: "a.gpx")
        let healthToken = try await token(store, title: "Health")
        #expect(points.filter { $0.source == .gpx }.allSatisfy { $0.importRun == gpxToken })
        #expect(points.filter { $0.source == .health }.allSatisfy { $0.importRun == healthToken })
        #expect(gpxToken != healthToken)
        #expect(try await store.batchUpload(batch.id) == points, "the upload read carries the same tokens")
        #expect(try store.withCurrentBatch(batch.id) { $0 } == points)
    }

    @Test func theCurrentBatchLeavesOutPointsUndoneAfterItWasRead() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: 4), origin: .phone, endOfStream: true)
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(track(from: 1_000, count: 5, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        #expect(try await store.batchPoints(batch.id).count == 9)

        let run = try #require(try await store.importRuns().first)
        try await store.undoImport(run.id)
        let current = try store.withCurrentBatch(batch.id) { $0 }
        #expect(current.count == 4)
        #expect(current.allSatisfy { $0.source == .phone })
    }
}
