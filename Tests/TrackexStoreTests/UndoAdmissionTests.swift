import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A key an undo has still to remove is not stored again, also when a day deletion took its point and the later
/// import files it under another day. Synthetic coordinates only.
@Suite struct UndoAdmissionTests {
    private static let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400 * 3))
    /// Three hub deletes in two blocks. The last point is filed under the next day by its offset.
    private static let points: [Point] = {
        var points = track(from: 0, count: 2_001, source: .gpx)
        points[2_000].utcOffsetMinutes = 720
        return points
    }()

    @Test(arguments: [0, 2_000])
    func aKeyAwaitingUndoIsNotStoredAgain(cut: Int) async throws {
        let database = try TempDatabase()
        // The first and the last key of the run, the last now under this day, and one point of its own.
        var moved = Self.points[2_000]
        moved.utcOffsetMinutes = 0
        let later = [Self.points[0], moved, makePoint(30_000, source: .gpx)]
        let tracking = makePoint(20_000)
        let run: Int64
        do {
            let store = try database.open(clock: Self.clock)
            _ = try await store.pointSink.commit([tracking], origin: .phone, endOfStream: true)
            _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
                .commit(Self.points, origin: .gpx(routeID: "a#0"), endOfStream: true)
            run = try #require(try await store.importRuns().first).id
            #expect(Self.points[2_000].day == day2)
            _ = try await store.deleteLocally(.day(day2))
            let stop = Self.points[cut].timestamp.storeMilliseconds
            try await store.writer.write { db in
                try db.execute(sql: """
                    CREATE TEMP TRIGGER stop BEFORE INSERT ON undone_key WHEN NEW.t_ms = \(stop)
                    BEGIN SELECT RAISE(ABORT, 'stopped'); END
                    """)
            }
            #expect(try await store.undoImport(run) == cut)
            try store.close()
        }

        let store = try database.open(clock: Self.clock)
        let sink = store.pointSink.importing(.gpx, title: "b.gpx")
        let preview = try await sink.preview(later, origin: .gpx(routeID: "b#0"))
        #expect(preview.receipt == PointSinkReceipt(stored: 1, droppedByTombstone: 2))
        let receipt = try await sink.commit(later, origin: .gpx(routeID: "b#0"), endOfStream: true)
        #expect(receipt == preview.receipt)

        #expect(try await store.finishImportUndos() == 2_000 - cut)
        let left = try await store.pendingPoints()
        #expect(Set(left.map(\.timestamp)) == [tracking.timestamp, later[2].timestamp])
        #expect(try await sink.preview(Array(later[0..<2]), origin: .gpx(routeID: "c#0")).receipt
            == PointSinkReceipt(droppedByTombstone: 2))
    }
}
