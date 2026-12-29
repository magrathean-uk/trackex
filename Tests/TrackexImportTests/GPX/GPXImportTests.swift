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
        let tracks = try GPXImporter.parse(gpxFixture("two-segments-1.1.gpx"), utcOffsetMinutes: { _ in 60 })
        #expect(tracks.count == 1)
        let p = tracks[0]
        #expect(p.count == 10)
        #expect(p.allSatisfy { $0.source == .gpx && $0.utcOffsetMinutes == 60 })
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

    @Test func truncatedGPXIsRefusedBeforeImportingAnyPoints() async throws {
        let fixture = try gpxFixture("two-segments-1.1.gpx")
        let text = try #require(String(bytes: fixture, encoding: .utf8))
        let documentEnd = try #require(text.range(of: "</gpx>", options: .backwards))
        let truncated = Data(text[..<documentEnd.lowerBound].utf8)
        let store = try PhoneStore.inMemory()

        #expect(throws: GPXImportError.notGPX) { try GPXImporter.parse(truncated) }
        await #expect(throws: GPXImportError.notGPX) {
            try await GPXImporter(sink: store.pointSink).importFile(truncated, fileID: "truncated")
        }
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func importStoresSourceGPX() async throws {
        let store = try PhoneStore.inMemory()
        let summary = try await GPXImporter(sink: store.pointSink)
            .importFile(gpxFixture("two-segments-1.1.gpx"), fileID: "f")
        #expect(summary.segments == 2 && summary.parsedPoints == 10 && summary.receipt.stored == 10)
        #expect(try await store.pendingPoints().allSatisfy { $0.source == .gpx })
    }

    @Test func importFilesTheEdgeHoursUnderTheLocalDay() async throws {
        // 23:30 UTC on 1 March is 01:30 on 2 March at UTC+2: the local day is the 2nd.
        let data = Data(Self.legacy(points: [
            Fix(lat: "10", time: "2026-03-01T23:30:00Z"), Fix(lat: "10.0001", time: "2026-03-01T23:30:10Z")
        ]).utf8)
        let store = try PhoneStore.inMemory()
        let summary = try await GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 120 })
            .importFile(data, fileID: "late")
        #expect(summary.receipt.stored == 2)
        let stored = try await store.pendingPoints()
        #expect(stored.allSatisfy { $0.utcOffsetMinutes == 120 && $0.day.day == 2 })
    }

    @Test func impossibleValuesAreCleanedOrSkippedAndCounted() throws {
        let data = Data(Self.legacy(points: [
            Fix(lat: "10", time: "2026-03-01T12:00:00Z", extras: "<course>360</course><speed>inf</speed>"),
            Fix(lat: "91", time: "2026-03-01T12:00:10Z"),
            Fix(lat: "10.0001", time: "2026-03-01T12:00:20Z", extras: "<course>nan</course>"),
            Fix(lat: "10.0002", time: "1980-03-01T12:00:30Z"),
            Fix(lat: "10.0003", time: "2150-03-01T12:00:40Z")
        ]).utf8)
        let result = try GPXImporter.parseCounting(data, utcOffsetMinutes: { _ in 0 })
        #expect(result.skipped == 3 && result.segments == 1)
        let p = try #require(result.tracks.first)
        #expect(p.count == 2)
        #expect(p.allSatisfy { $0.course == -1 && $0.speed.isFinite && $0.speed >= 0 })
        #expect(p.allSatisfy { $0.latitude.isFinite && abs($0.latitude) <= 90 })
        #expect(p[0].breakBefore && !p[1].breakBefore)
    }

    @Test func aFileOfOnlyImpossiblePointsStoresNothingAndReportsThem() async throws {
        let data = Data(Self.legacy(points: [Fix(lat: "91", time: "2026-03-01T12:00:10Z")]).utf8)
        let store = try PhoneStore.inMemory()
        let summary = try await GPXImporter(sink: store.pointSink).importFile(data, fileID: "bad")
        #expect(summary.parsedPoints == 0 && summary.skippedPoints == 1 && summary.receipt.stored == 0)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func aFileAboveTheLimitIsRefusedWithAReadableMessage() async throws {
        let dir = try TempDirectory()
        let url = try Self.paddedFile("big.gpx", bytes: GPXImporter.maximumFileBytes + 1_000_000, in: dir)
        let sink = ReceiptSink()
        let error = await #expect(throws: GPXImportError.self) {
            _ = try await GPXImporter(sink: sink).importFile(at: url, fileID: "big")
        }
        #expect(await sink.commits == 0)
        let megabytes = (GPXImporter.maximumFileBytes + 2_000_000 - 1) / 1_000_000
        #expect(error == .tooLarge(megabytes: megabytes))
        #expect(error?.errorDescription?.contains("Split it") == true)
        // The message names the limit in force, not a stale figure.
        #expect(error?.errorDescription?.contains("under \(GPXImporter.maximumFileBytes / 1_000_000) MB") == true)
    }

    /// U-F7: the limit is what a phone can hold in memory, not what a disk can hold. The reader streams the XML and
    /// keeps no tree, but the file and all its points are in memory during an import, so a file of this size must be
    /// refused before it is read.
    @Test func aFileOfAHundredMegabytesIsRefusedBeforeItIsRead() async throws {
        let dir = try TempDirectory()
        let url = try Self.paddedFile("large.gpx", bytes: 100_000_000, in: dir)
        let sink = ReceiptSink()
        let error = await #expect(throws: GPXImportError.self) {
            _ = try await GPXImporter(sink: sink).importFile(at: url, fileID: "large")
        }
        #expect(error == .tooLarge(megabytes: 100))
        #expect(await sink.commits == 0)
    }

    @Test func aSmallFileIsReadFromDisk() async throws {
        let dir = try TempDirectory()
        let url = dir.url.appendingPathComponent("ok.gpx")
        try gpxFixture("two-segments-1.1.gpx").write(to: url)
        let sink = ReceiptSink()
        let summary = try await GPXImporter(sink: sink).importFile(at: url, fileID: "ok")
        #expect(summary.segments == 2 && summary.parsedPoints == 10 && summary.skippedPoints == 0)
        #expect(summary.receipt.stored == 10)
        #expect(await sink.commits == 1)
    }

    /// A file of `bytes` bytes that would import if its size were allowed: whitespace after the root element is valid XML.
    private static func paddedFile(_ name: String, bytes: Int, in directory: TempDirectory) throws -> URL {
        let url = directory.url.appendingPathComponent(name)
        var data = syntheticGPX([(march1, 4)])
        data.append(Data(repeating: 0x20, count: bytes - data.count))
        try data.write(to: url)
        return url
    }

    private struct Fix {
        var lat: String
        var time: String
        var extras = ""
    }

    /// A GPX 1.0 file with the given points (latitude, time and extra child elements as text).
    private static func legacy(points: [Fix]) -> String {
        let body = points.map {
            "<trkpt lat=\"\($0.lat)\" lon=\"-30\"><time>\($0.time)</time>\($0.extras)</trkpt>"
        }.joined()
        return "<?xml version=\"1.0\"?><gpx version=\"1.0\" creator=\"t\" "
            + "xmlns=\"http://www.topografix.com/GPX/1/0\"><trk><trkseg>\(body)</trkseg></trk></gpx>"
    }
}

@Suite struct GPXCancelTests {
    /// A GPX 1.0 file of `tracks` tracks of `count` points each.
    static func file(tracks: Int, count: Int = 4) -> Data {
        let body: String = (0..<tracks).map { (t: Int) -> String in
            let points: String = (0..<count).map { (i: Int) -> String in
                "<trkpt lat=\"\(10 + t).000000\" lon=\"-30.00\(i)000\"><time>2026-03-0\(t + 1)T12:00:\(10 + i)Z</time></trkpt>"
            }.joined()
            return "<trk><trkseg>\(points)</trkseg></trk>"
        }.joined()
        let xml: String = "<?xml version=\"1.0\"?><gpx version=\"1.0\" creator=\"t\" "
            + "xmlns=\"http://www.topografix.com/GPX/1/0\">\(body)</gpx>"
        return Data(xml.utf8)
    }

    @Test func aCancelMidFileKeepsWholeTracksAndCountsThem() async throws {
        let store = try PhoneStore.inMemory()
        let box = ImportTaskBox()
        let sink = CancellingSink(store.pointSink, after: 2) { box.task?.cancel() }
        let data = Self.file(tracks: 5)
        let task = Task { () throws -> GPXImportSummary in
            while box.task == nil { await Task.yield() }
            return try await GPXImporter(sink: sink).importFile(data, fileID: "f")
        }
        box.task = task
        let summary = try await task.value
        #expect(summary.cancelled && summary.tracks == 5 && summary.tracksImported == 2)
        #expect(summary.receipt.stored == 8 && sink.committed == 2)
        #expect(try await store.pendingPoints().count == 8)

        // Importing the same file again adds only the rest.
        let again = try await GPXImporter(sink: store.pointSink).importFile(data, fileID: "f")
        #expect(!again.cancelled && again.tracksImported == 5)
        #expect(again.receipt.stored == 12 && again.receipt.duplicates == 8)
        #expect(try await store.pendingPoints().count == 20)
    }

    @Test func aTaskCancelledBeforeAnyCommitImportsNothing() async throws {
        let store = try PhoneStore.inMemory()
        let data = Self.file(tracks: 3)
        let summary = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GPXImporter(sink: store.pointSink).importFile(data, fileID: "f")
        }.value
        #expect(summary.cancelled && summary.tracksImported == 0 && summary.receipt.stored == 0)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func progressIsPointsCommittedOfPointsParsed() async throws {
        let store = try PhoneStore.inMemory()
        let seen = GPXProgressLog()
        _ = try await GPXImporter(sink: store.pointSink).importFile(Self.file(tracks: 3), fileID: "f") { seen.add($0) }
        #expect(seen.all == [(0, 12), (4, 12), (8, 12), (12, 12)].map { GPXImportProgress(done: $0.0, total: $0.1) })
    }
}

final class GPXProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [GPXImportProgress] = []
    var all: [GPXImportProgress] { lock.withLock { stored } }
    func add(_ value: GPXImportProgress) { lock.withLock { stored.append(value) } }
}

final class ImportTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Task<GPXImportSummary, any Error>?
    var task: Task<GPXImportSummary, any Error>? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
