import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// A synthetic GPX 1.1 file in open ocean: one track per entry of `tracks`, each a walk north of
/// `count` points 10 s apart starting at `start` (seconds since 1970, UTC).
func syntheticGPX(_ tracks: [(start: TimeInterval, count: Int)]) -> Data {
    let iso = ISO8601DateFormatter()
    var text = #"<?xml version="1.0" encoding="UTF-8"?><gpx version="1.1" creator="test" "#
        + #"xmlns="http://www.topografix.com/GPX/1/1">"#
    for (t, track) in tracks.enumerated() {
        text += "<trk><name>t\(t)</name><trkseg>"
        for i in 0..<track.count {
            let lat = 10.0 + Double(i) * 0.0001
            let time = iso.string(from: Date(timeIntervalSince1970: track.start + Double(i) * 10))
            text += #"<trkpt lat="\#(lat)" lon="-30.0"><time>\#(time)</time></trkpt>"#
        }
        text += "</trkseg></trk>"
    }
    return Data((text + "</gpx>").utf8)
}

/// 2026-03-01T12:00:00Z.
let march1 = 1_772_366_400.0

@Suite struct ImportPreviewTests {
    @Test func gpxPreviewCountsRoutesPointsDaysAndDropsAndCommitsNothing() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
        // Track 0 is stored already from an earlier file; track 1 is new, on the next day.
        _ = try await importer.importFile(syntheticGPX([(march1, 8)]), fileID: "earlier.gpx")
        let zone = ZoneCircle(centre: Coordinate(latitude: 10.0, longitude: -30.0), radiusMetres: 20)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: zone))
        let rowsBefore = try await store.pendingPoints().count

        let data = syntheticGPX([(march1, 8), (march1 + 86_400, 12)])
        let plan = try await importer.prepare(data, fileID: "new.gpx", previewer: store.pointSink)
        let p = plan.preview
        #expect(p.routes == 2)
        #expect(p.points == 20)
        #expect(p.skipped == 0)
        #expect(p.firstDay == LocalDay("2026-03-01"))
        #expect(p.lastDay == LocalDay("2026-03-02"))
        #expect(p.receipt.droppedInZone > 0)
        #expect(p.receipt.duplicates > 0)
        // Preparing (and dropping the plan, as Cancel does) leaves the store as it was.
        #expect(try await store.pendingPoints().count == rowsBefore)

        let summary = try await importer.importPlan(plan, checkingWith: store.pointSink)
        #expect(summary.receipt == p.receipt)
        #expect(try await store.pendingPoints().count == rowsBefore + p.receipt.stored)
    }

    @Test func cancelledPreparationThrowsAndWritesNothing() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
        let data = syntheticGPX([(march1, 5), (march1 + 3_600, 5)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await importer.prepare(data, fileID: "x.gpx", previewer: store.pointSink)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func healthPreviewCountsNewRoutesAndChangesNoState() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let first = UUID()
        health.save(first, healthRoute(count: 6))
        let importer = makeImporter(health, store)
        _ = try await importer.run()
        let anchor = try await store.healthAnchor()
        // A second route repeats the last two points of the first (duplicates) and adds one unusable fix.
        var second = healthRoute(count: 5, lon: 40.0004, start: healthStart.addingTimeInterval(40))
        second.append(HealthRoutePoint(timestamp: healthStart.addingTimeInterval(500), latitude: 95, longitude: 0))
        let secondID = UUID()
        health.save(secondID, second)

        let preview = try await importer.preview(with: store.pointSink).preview
        #expect(preview.routes == 1)
        #expect(preview.points == 5)
        #expect(preview.skipped == 1)
        #expect(preview.receipt.duplicates == 2 && preview.overlapping == 0)
        #expect(try await store.healthAnchor() == anchor)
        #expect(try await !store.isRouteImported(secondID))
        #expect(try await store.pendingPoints().count == 6)

        let report = try await importer.run()
        #expect(report.stored == preview.receipt.stored)
        #expect(report.duplicates == preview.receipt.duplicates)
    }
}

private actor FailSecondTrack: PointSink {
    let sink: any PointSink
    var attempts = 0
    init(_ sink: any PointSink) { self.sink = sink }
    func ackedSeq(installID: UUID) async throws -> Int { 0 }
    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        attempts += 1
        if attempts == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        return try await sink.commit(points, origin: origin, endOfStream: endOfStream)
    }
}

extension ImportPreviewTests {
    @Test func failureAfterOneTrackReportsOnlyCommittedPoints() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: FailSecondTrack(store.pointSink))
        let data = syntheticGPX([(march1, 5), (march1 + 600, 7), (march1 + 1200, 3)])
        let plan = try await importer.prepare(data, fileID: "routes.gpx", previewer: store.pointSink)
        do {
            _ = try await importer.importPlan(plan, checkingWith: store.pointSink)
            Issue.record("Expected the second track to fail")
        } catch let error as GPXPartialFailure {
            #expect(error.tracksImported == 1 && error.tracks == 3)
            #expect(error.receipt.stored == 5)
            #expect(error.localizedDescription.contains("1 of 3 tracks"))
            #expect(try await store.pendingPoints().count == 5)
        }
    }
}
