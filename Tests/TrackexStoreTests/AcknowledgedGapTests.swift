import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// What an acknowledged batch says about the Watch's privacy gaps: a gap the request carried is confirmed, and one that
/// came meanwhile gets a carrier again. The acknowledgement reads only the times it needs for that.
@Suite struct AcknowledgedGapTests {
    private let other = UUID()

    private func ms(_ second: TimeInterval) -> Int64 { makePoint(second).timestamp.storeMilliseconds }

    private func gap(_ second: TimeInterval, _ install: UUID = watchInstall) -> WatchPrivacyGap {
        WatchPrivacyGap(deviceID: install.uuidString, afterMilliseconds: ms(second))
    }

    private func add(_ gap: WatchPrivacyGap, _ store: PhoneStore) async throws {
        try await store.writer.write { db in
            try db.execute(sql: "INSERT INTO watch_privacy_gap (watch_install, after_ms) VALUES (?, ?)",
                           arguments: [gap.deviceID, gap.afterMilliseconds])
        }
    }

    /// A batch in flight with fixes of two Watches, the phone, an import and a Watch fix from before the install was kept.
    private func inFlight() async throws -> (PhoneStore, Int64) {
        let store = try PhoneStore.inMemory()
        let sink = store.pointSink
        for second in [10, 20] as [TimeInterval] {
            _ = try await sink.commit(
                [makePoint(second, metresNorth: second, source: .watch)], origin: watchOrigin(Int(second) / 10), endOfStream: true)
        }
        _ = try await sink.commit([makePoint(40, source: .watch)], origin: watchOrigin(1, install: other), endOfStream: true)
        _ = try await sink.commit([makePoint(90)], origin: .phone, endOfStream: true)
        _ = try await sink.importing(.gpx, title: "a.gpx").commit(
            [makePoint(95, source: .gpx)], origin: .gpx(routeID: "a#0"), endOfStream: true)
        try await store.writer.write { db in
            let id = try #require(try PointRows.insert(makePoint(80, source: .watch), db))
            try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
        }
        let batch = try #require(try await store.formBatch())
        #expect(batch.pointCount == 6)
        try await store.markInFlight(batch.id)
        return (store, batch.id)
    }

    private func unconfirmed(_ store: PhoneStore) async throws -> [WatchPrivacyGap] {
        try await store.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT watch_install, after_ms FROM watch_privacy_gap WHERE pending = 1 ORDER BY after_ms")
                .map { WatchPrivacyGap(deviceID: $0["watch_install"], afterMilliseconds: $0["after_ms"]) }
        }
    }

    /// Acknowledges the batch and returns the SQL that ran for it.
    private func statementsOfAcknowledging(
        _ batch: Int64, _ sent: [WatchPrivacyGap], _ store: PhoneStore
    ) async throws -> [String] {
        let statements = Mutex<[String]>([])
        try await store.writer.write { db in
            db.trace { event in
                if case .statement(let statement) = event { statements.withLock { $0.append(statement.sql) } }
            }
        }
        try await store.acknowledgeBatch(batch, watchPrivacyGaps: sent)
        try await store.writer.write { db in db.trace(options: []) }
        return statements.withLock { $0 }
    }

    @Test func onlyGapsBeforeAnInstallsLatestFixCount() async throws {
        let (store, batch) = try await inFlight()
        // At the latest fix of its Watch, or after it, a gap is not this batch's; the other sources' later fixes and the
        // Watch fix without an install say nothing about it.
        for second in [5, 19.999, 20, 21] as [TimeInterval] { try await add(gap(second), store) }
        for second in [20, 40] as [TimeInterval] { try await add(gap(second, other), store) }
        let expected = Set([gap(5), gap(19.999), gap(20, other)])
        try await store.writer.read { db in
            let narrow = try WatchPrivacyGapRows.pending(inBatch: batch, db)
            #expect(Set(narrow) == expected)
            #expect(try narrow == WatchPrivacyGapRows.pending(for: PhoneStore.batchRows(batch, db), db))
            #expect(try WatchPrivacyGapRows.pending(inBatch: 9_999, db).isEmpty)
        }
    }

    @Test func aGapThatCameWithTheRequestOutstandingGetsACarrierAgain() async throws {
        let (store, batch) = try await inFlight()
        try await add(gap(5), store)
        let sent = try store.withCurrentBatchAndWatchGaps(batch) { _, gaps in gaps }
        #expect(sent == [gap(5)])
        for late in [gap(15), gap(30, other), gap(25)] { try await add(late, store) }

        let statements = try await statementsOfAcknowledging(batch, sent, store)
        #expect(statements.contains { $0.contains("MAX(point.t_ms)") })
        // The batch is never rebuilt. Whole points are read only to find the successor that takes a late gap: one
        // lookup for the gap at 15 and one for the other Watch's at 30.
        #expect(!statements.contains { $0.contains("import_run") })
        let pointReads = statements.filter { $0.contains("point.utc_offset_min") }
        #expect(pointReads.count == 2)
        #expect(pointReads.allSatisfy { $0.contains("t_ms > ? AND upload_withdrawn = 0") && !$0.contains("pending_upload") })

        // The gap at 25 lies after everything its Watch had in the batch, so nothing carries it yet.
        #expect(try await unconfirmed(store) == [gap(15), gap(25), gap(30, other)])
        let waiting = try await store.pendingPoints()
        #expect(Set(waiting.map { "\($0.uploadDeviceID ?? "") \($0.timestamp.storeMilliseconds)" })
            == ["\(watchInstall.uuidString) \(ms(20))", "\(other.uuidString) \(ms(40))"])
    }

    @Test func anOrdinaryAcknowledgementReadsNoPoint() async throws {
        let (store, batch) = try await inFlight()
        try await add(gap(5), store)
        let sent = try store.withCurrentBatchAndWatchGaps(batch) { _, gaps in gaps }
        #expect(sent == [gap(5)])

        let statements = try await statementsOfAcknowledging(batch, sent, store)
        #expect(statements.contains { $0.contains("MAX(point.t_ms)") })
        for column in ["point.utc_offset_min", "import_run"] {
            #expect(!statements.contains { $0.contains(column) }, "\(column)")
        }
        #expect(try await unconfirmed(store).isEmpty)
        #expect(try await store.pendingPoints().isEmpty)
    }

    /// Queueing the carrier is the last write. A failure there takes the whole acknowledgement back, and once it has
    /// succeeded a second one is refused.
    @Test func aFailedAcknowledgementRollsBackAndAReplayIsRefused() async throws {
        let (store, batch) = try await inFlight()
        try await add(gap(5), store)
        try await add(gap(15), store)
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER stop_carrier BEFORE INSERT ON pending_upload BEGIN SELECT RAISE(ABORT, 'stop'); END
                """)
        }
        await #expect(throws: DatabaseError.self) {
            try await store.acknowledgeBatch(batch, watchPrivacyGaps: [gap(5)])
        }
        #expect(try await store.operation(batch)?.state == .inFlight)
        #expect(try await unconfirmed(store) == [gap(5), gap(15)])
        #expect(try await store.pendingPoints().count == 6)

        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER stop_carrier") }
        try await store.acknowledgeBatch(batch, watchPrivacyGaps: [gap(5)])
        await #expect(throws: StoreError.operationNotAvailable(batch)) {
            try await store.acknowledgeBatch(batch, watchPrivacyGaps: [gap(5)])
        }
        #expect(try await unconfirmed(store) == [gap(15)])
        #expect(try await store.pendingPoints().map(\.timestamp.storeMilliseconds) == [ms(20)])
    }

    /// A deletion can empty a batch while its request is out.
    @Test func aBatchPrunedToNothingConfirmsNoGap() async throws {
        let (store, batch) = try await inFlight()
        try await add(gap(5), store)
        try await store.writer.write { db in try db.execute(sql: "DELETE FROM pending_upload WHERE batch_id = ?", arguments: [batch]) }
        try await store.acknowledgeBatch(batch)
        #expect(try await unconfirmed(store) == [gap(5)])
        #expect(try await store.pendingPoints().isEmpty)
    }
}
