import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexImport
@testable import TrackexStore

/// The breaks an import gives to stored points: a preview keeps them for the files after, and they are written only
/// with an accepted commit. Synthetic positions in open ocean; each recording keeps a few metres to its own side.
@Suite struct ImportLineStartTests {
    private static func point(_ seconds: Double, side: Int) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: march1 + seconds), utcOffsetMinutes: 0,
            latitude: 10 + seconds * 0.000_025, longitude: -30 + Double(side) * 0.000_05, altitude: nil,
            horizontalAccuracy: -1, speed: -1, course: -1, source: .gpx)
    }

    /// One GPX track with one segment.
    private static func file(_ times: [Double], side: Int) -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let points: String = times.map { seconds -> String in
            let p = point(seconds, side: side)
            return "<trkpt lat=\"\(p.latitude)\" lon=\"\(p.longitude)\"><time>\(iso.string(from: p.timestamp))</time></trkpt>"
        }.joined()
        return Data(("<?xml version=\"1.0\"?><gpx version=\"1.1\" creator=\"t\" "
            + "xmlns=\"http://www.topografix.com/GPX/1/1\"><trk><trkseg>\(points)</trkseg></trk></gpx>").utf8)
    }

    private static func importer(_ sink: any PointSink) -> GPXImporter {
        GPXImporter(sink: sink, utcOffsetMinutes: { _ in 0 })
    }

    /// Previews the files together, then commits them in order, which must do what each preview said. Returns the
    /// previews and the points the store then holds, oldest first.
    private static func previewedThenImported(
        _ files: [Data], into store: PhoneStore
    ) async throws -> (previews: [ImportPreview], points: [Point]) {
        var seen = PreviewedPoints()
        var plans: [GPXImportPlan] = []
        for (index, data) in files.enumerated() {
            plans.append(try await importer(store.pointSink)
                .prepare(data, fileID: "\(index).gpx", previewer: store.pointSink, seen: &seen))
        }
        for plan in plans {
            let summary = try await importer(store.pointSink).importPlan(plan, checkingWith: store.pointSink)
            #expect(summary.receipt == plan.preview.receipt)
            #expect(summary.overlappingPoints == plan.preview.overlapping)
        }
        let points = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        return (plans.map(\.preview), points)
    }

    /// One file for each time, the one at 650 s on a side of its own.
    private static func singlePointFiles(_ times: [Double]) -> [Data] {
        times.map { file([$0], side: $0 == 650 ? 1 : 2) }
    }

    /// The point at 700 s is stored, or comes from a file before in the same preview, after one at 99 s: more than the
    /// segment gap earlier. The file with 650 s marks it as a line start, so the file with 675 s is no overlap.
    /// Without that in the preview, it reads as one.
    @Test(arguments: [[650.0, 675, 650, 675], [675, 650, 675, 650]], [true, false])
    func aPreviewKeepsTheLineStartsOfTheFilesBefore(order: [Double], stored: Bool) async throws {
        let store = try PhoneStore.inMemory()
        var files: [Data] = []
        if stored {
            _ = try await store.pointSink.commit([Self.point(700, side: 0)], origin: .gpx(routeID: "held"), endOfStream: true)
        } else {
            // One track segment, but no line leads from 99 s to 700 s, though 700 s has no break of its own.
            files.append(Self.file([99, 700], side: 0))
        }
        files += Self.singlePointFiles(order)

        let result = try await Self.previewedThenImported(files, into: store)
        let previews = result.previews.suffix(4)
        #expect(previews.map(\.overlapping) == [0, 0, 0, 0])
        #expect(previews.map(\.receipt.stored) == [1, 1, 0, 0])
        #expect(previews.map(\.receipt.duplicates) == [0, 0, 1, 1])
        let times = (stored ? [] : [99.0]) + [650, 675, 700]
        #expect(result.points.map { $0.timestamp.timeIntervalSince1970 - march1 } == times)
        #expect(RouteSegments.split(result.points).map(\.count) == times.map { _ in 1 })
    }

    /// No more than the segment gap before 700 s, the first file draws a line over 650 s and 675 s: the files after
    /// are overlaps, in the preview and in the commit.
    @Test(arguments: [[650.0, 675, 650, 675], [675, 650, 675, 650]], [100.0, 400])
    func aLineAcrossTheFilesAfterLeavesThemOut(order: [Double], start: Double) async throws {
        let store = try PhoneStore.inMemory()
        let files = [Self.file([start, 700], side: 0)] + Self.singlePointFiles(order)

        let result = try await Self.previewedThenImported(files, into: store)
        let previews = result.previews.suffix(4)
        #expect(previews.map(\.overlapping) == [1, 1, 1, 1])
        #expect(previews.map(\.receipt.stored) == [0, 0, 0, 0])
        #expect(previews.map(\.receipt.duplicates) == [0, 0, 0, 0])
        #expect(result.points.map { $0.timestamp.timeIntervalSince1970 - march1 } == [start, 700])
        #expect(RouteSegments.split(result.points).map(\.count) == [2])
    }

    /// A store with one acknowledged point at 700 s that has no break.
    private func acknowledgedPoint() async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([Self.point(700, side: 0)], origin: .gpx(routeID: "held"), endOfStream: true)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try await store.acknowledgeBatch(batch.id)
        #expect(try await store.pendingPoints().isEmpty)
        return store
    }

    /// The points as time and break, and the number waiting for upload.
    private func rows(_ store: PhoneStore) async throws -> [String] {
        try await store.writer.read { db in
            let points = try Row.fetchAll(db, sql: "SELECT t_ms, break_before FROM point ORDER BY t_ms").map { row -> String in
                "\((row["t_ms"] as Int64) - Int64(march1 * 1000)) \(row["break_before"] as Bool)"
            }
            let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_upload") ?? -1
            return points + ["pending \(pending)"]
        }
    }

    @Test func anImportUnderStaleRulesLeavesAnAcknowledgedPointAlone() async throws {
        let store = try await acknowledgedPoint()
        let importer = Self.importer(store.pointSink)
        let plan = try await importer.prepare(Self.file([650], side: 1), fileID: "a.gpx", previewer: store.pointSink)
        try await store.zoneStore.save(Zone(
            id: UUID(), name: "Z", circle: ZoneCircle(centre: Coordinate(latitude: 20, longitude: -30), radiusMetres: 50)))
        let before = try await rows(store)

        let summary = try await importer.importPlan(plan, checkingWith: store.pointSink)
        #expect(summary.rulesChanged && summary.receipt == PointSinkReceipt())
        #expect(try await rows(store) == before)
    }

    @Test func anInterruptedImportLeavesAnAcknowledgedPointAlone() async throws {
        let store = try await acknowledgedPoint()
        try await store.writer.write { db in
            try db.execute(sql: "CREATE TEMP TRIGGER stop BEFORE INSERT ON point BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        }
        let before = try await rows(store)
        await #expect(throws: (any Error).self) {
            try await Self.importer(store.pointSink).importFile(Self.file([650], side: 1), fileID: "a.gpx")
        }
        #expect(try await rows(store) == before)
    }

    /// A cancel after the first block. With the point near the held one in the second block, the held one is left as
    /// it was; with points of the first block near it, it has its break already, so nothing is joined to it and the
    /// rest is no overlap.
    @Test(arguments: [false, true])
    func aLineStartIsWrittenWithTheFirstBlockThatNeedsIt(early: Bool) async throws {
        // The last point of the file, and the held one just after it.
        let (last, held): (Double, Double) = early ? (2_000, 2_011) : (3_000, 3_010)
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit([Self.point(held, side: 0)], origin: .gpx(routeID: "held"), endOfStream: true)
        // One block of points a second apart, and one more.
        let data = Self.file((0..<GPXImporter.pointsPerBlock).map(Double.init) + [last], side: 1)
        let importer = Self.importer(store.pointSink)
        // The row of the held point, as `rows` writes it.
        let heldRow = { (broken: Bool) in "\(Int64(held * 1000)) \(broken)" }

        let cancelled = try await Task {
            try await importer.importFile(data, fileID: "a.gpx") { progress in
                if progress.done > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(cancelled.cancelled && cancelled.pointsDone == GPXImporter.pointsPerBlock)
        let afterCancel = try await rows(store)
        #expect(afterCancel.contains(heldRow(early)))

        let again = try await importer.importFile(data, fileID: "a.gpx")
        #expect(again.overlappingPoints == 0 && again.receipt.stored == 1)
        #expect(try await rows(store).contains(heldRow(true)))
        #expect(try await store.pendingPoints().count == GPXImporter.pointsPerBlock + 2)
    }
}
