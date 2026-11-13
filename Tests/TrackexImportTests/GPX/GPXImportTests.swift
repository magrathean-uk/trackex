import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

func gpxFixture(_ name: String) throws -> Data {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/gpx/\(name)")
    return try Data(contentsOf: url)
}

@Suite struct GPXImportTests {
    @Test func gpx11SegmentsBreakAndSpeeds() throws {
        let tracks = try GPXImporter.parse(gpxFixture("two-segments-1.1.gpx"))
        #expect(tracks.count == 1)
        let p = tracks[0]
        #expect(p.count == 10)
        #expect(p.allSatisfy { $0.source == .gpx && $0.utcOffsetMinutes == 0 })
        #expect(p.enumerated().filter { $0.element.breakBefore }.map(\.offset) == [0, 5])
        // Segment one carries the file's speed (extension); segment two derives 30 m / 10 s.
        #expect(p[0..<5].allSatisfy { $0.speed == 2.5 })
        #expect(p[5..<10].allSatisfy { abs($0.speed - 3.0) < 0.05 })
        #expect(p[0].altitude == 100)
    }

    @Test func gpx10UsesFileSpeedAndCourse() throws {
        let p = try GPXImporter.parse(gpxFixture("legacy-1.0.gpx"))[0]
        #expect(p.count == 4)
        #expect(p.allSatisfy { $0.speed == 4.0 && $0.course == 0 })
        #expect(p[0].breakBefore && !p[1].breakBefore)
    }

    @Test func pointsWithoutTimeAreRefusedWithAMessage() async throws {
        let data = try gpxFixture("missing-time-1.1.gpx")
        #expect(throws: GPXImportError.missingTime(count: 1)) { try GPXImporter.parse(data) }
        let message = GPXImportError.missingTime(count: 1).errorDescription
        #expect(message == "1 track point has no time, so the file was not imported.")
        let store = try PhoneStore.inMemory()
        await #expect(throws: GPXImportError.missingTime(count: 1)) {
            try await GPXImporter(sink: store.pointSink).importFile(data, fileID: "bad")
        }
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func nonGPXAndEmptyFilesAreRefused() {
        #expect(throws: GPXImportError.notGPX) { try GPXImporter.parse(Data("not xml".utf8)) }
        let ns = "http://www.topografix.com/GPX/1/1"
        let empty = Data("<?xml version=\"1.0\"?><gpx version=\"1.1\" creator=\"x\" xmlns=\"\(ns)\"></gpx>".utf8)
        #expect(throws: GPXImportError.noTrackPoints) { try GPXImporter.parse(empty) }
    }

    @Test func importStoresSourceGPX() async throws {
        let store = try PhoneStore.inMemory()
        let summary = try await GPXImporter(sink: store.pointSink)
            .importFile(gpxFixture("two-segments-1.1.gpx"), fileID: "f")
        #expect(summary.segments == 2 && summary.parsedPoints == 10 && summary.receipt.stored == 10)
        #expect(try await store.pendingPoints().allSatisfy { $0.source == .gpx })
    }
}
