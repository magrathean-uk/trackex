import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

@Suite struct TimelineImportTests {
    @Test func recordsFileImportsEveryPositionAndCountsUnknownEntries() async throws {
        let sink = CountingSink()
        let report = try await TimelineImporter(sink: sink).importFile(at: TimelineFixtures.records)
        #expect(report.pointsRead == 9)
        #expect(report.unknownEntries == 2)
        #expect(report.stored == 9)
        #expect(sink.points == 9)
    }

    @Test func recordFieldsMapToThePoint() throws {
        let object = ["latitudeE7": 481_234_567, "longitudeE7": -115_000_000, "accuracy": 12, "velocity": 3,
                      "heading": 270, "altitude": 512, "timestamp": "2026-03-01T12:00:00.250Z"] as [String: Any]
        let point = try #require(TimelineParsing.recordPoint(object))
        #expect(point.source == .timeline)
        #expect(abs(point.latitude - 48.1234567) < 1e-9)
        #expect(abs(point.longitude + 11.5) < 1e-9)
        #expect(point.timestamp == Date(timeIntervalSince1970: 1_772_366_400.25))
        #expect(point.horizontalAccuracy == 12 && point.speed == 3 && point.course == 270 && point.altitude == 512)
        let bare = try #require(
            TimelineParsing.recordPoint(["latitudeE7": 1, "longitudeE7": 1, "timestampMs": "1772366400000"]))
        #expect(bare.speed == -1 && bare.course == -1 && bare.horizontalAccuracy == -1 && bare.altitude == nil)
        #expect(bare.timestamp == Date(timeIntervalSince1970: 1_772_366_400))
    }

    @Test func recordsRefuseBadInput() {
        #expect(TimelineParsing.recordPoint(["latitudeE7": 1, "longitudeE7": 1]) == nil)
        let time = "2026-03-01T12:00:00Z"
        #expect(TimelineParsing.recordPoint(["latitudeE7": 910_000_000, "longitudeE7": 0, "timestamp": time]) == nil)
        #expect(TimelineParsing.recordPoint(["latitudeE7": 0, "longitudeE7": 1_810_000_000, "timestamp": time]) == nil)
        #expect(TimelineParsing.recordPoint(["latitudeE7": true, "longitudeE7": 0, "timestamp": time]) == nil)
        #expect(TimelineParsing.recordPoint(["latitudeE7": 0, "longitudeE7": 0, "timestamp": "yesterday"]) == nil)
    }

    @Test func timesWithoutAZoneAreFiledUnderTheLocalDay() throws {
        // 23:30 UTC on 1 March is 01:30 on 2 March at UTC+2.
        let utc = try #require(TimelineParsing.recordPoint(
            ["latitudeE7": 1, "longitudeE7": 1, "timestamp": "2026-03-01T23:30:00Z"], localOffset: { _ in 120 }))
        #expect(utc.utcOffsetMinutes == 120 && utc.day.day == 2)
        let ms = try #require(TimelineParsing.recordPoint(
            ["latitudeE7": 1, "longitudeE7": 1, "timestampMs": "1772407800000"], localOffset: { _ in 120 }))
        #expect(ms.utcOffsetMinutes == 120 && ms.day.day == 2)
        // An offset written in the file stays.
        let own = try #require(TimelineParsing.recordPoint(
            ["latitudeE7": 1, "longitudeE7": 1, "timestamp": "2026-03-01T23:30:00-05:00"], localOffset: { _ in 120 }))
        #expect(own.utcOffsetMinutes == -300)
    }

    @Test func importerPassesItsOffsetToRecords() async throws {
        let store = try PhoneStore.inMemory()
        let report = try await TimelineImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 90 })
            .importFile(at: TimelineFixtures.records)
        #expect(report.stored == 9)
        #expect(try await store.pendingPoints().allSatisfy { $0.utcOffsetMinutes == 90 })
    }

    @Test func impossibleTimesAreRefusedNotTrapped() {
        func record(_ time: [String: Any]) -> Point? {
            let base: [String: Any] = ["latitudeE7": 1, "longitudeE7": 1]
            return TimelineParsing.recordPoint(base.merging(time) { $1 })
        }
        #expect(record(["timestamp": "0000-01-01T00:00:00Z"]) == nil)
        #expect(record(["timestamp": "1989-12-31T23:59:59Z"]) == nil)
        #expect(record(["timestamp": "2101-01-01T00:00:00Z"]) == nil)
        #expect(record(["timestamp": "9999-12-31T23:59:59Z"]) == nil)
        #expect(record(["timestampMs": 1e17]) == nil)
        #expect(record(["timestampMs": "1e300"]) == nil)
        #expect(record(["timestampMs": -1e15]) == nil)
        #expect(record(["timestamp": "1990-01-01T00:00:00Z"]) != nil)
        #expect(record(["timestamp": "2100-12-31T23:59:59Z"]) != nil)
    }

    @Test func poorFixesAreSkippedAndOddValuesBecomeUnknown() throws {
        let base: [String: Any] = ["latitudeE7": 1, "longitudeE7": 1, "timestamp": "2026-03-01T12:00:00Z"]
        #expect(TimelineParsing.recordPoint(base.merging(["accuracy": 101]) { $1 }) == nil)
        #expect(TimelineParsing.recordPoint(base.merging(["accuracy": 1500]) { $1 }) == nil)
        #expect(TimelineParsing.recordPoint(base.merging(["accuracy": 100]) { $1 })?.horizontalAccuracy == 100)
        #expect(TimelineParsing.recordPoint(base.merging(["accuracy": -1]) { $1 })?.horizontalAccuracy == -1)
        #expect(TimelineParsing.recordPoint(base)?.horizontalAccuracy == -1)
        let odd = try #require(TimelineParsing.recordPoint(
            base.merging(["heading": 360, "velocity": -4, "altitude": 1e12]) { $1 }))
        #expect(odd.course == -1 && odd.speed == -1 && odd.altitude == nil)
    }

    @Test func importCountsSkippedPoorFixes() async throws {
        let dir = try TempDirectory()
        let url = try dir.file("poor.json", """
            {"locations":[
            {"latitudeE7":1,"longitudeE7":1,"accuracy":20,"timestamp":"2026-03-01T12:00:00Z"},
            {"latitudeE7":2,"longitudeE7":2,"accuracy":900,"timestamp":"2026-03-01T12:00:05Z"},
            {"latitudeE7":3,"longitudeE7":3,"timestamp":"0000-01-01T00:00:00Z"}]}
            """)
        let sink = CountingSink()
        let report = try await TimelineImporter(sink: sink).importFile(at: url)
        #expect(report.pointsRead == 1 && report.unknownEntries == 2 && sink.points == 1)
    }

    @Test func segmentPathPointsWithImpossibleTimesAreSkipped() {
        let segment: [String: Any] = ["timelinePath": [
            ["point": "10.0°, -30.0°", "time": "2026-03-01T12:00:00Z"],
            ["point": "10.1°, -30.0°", "time": "0000-01-01T00:00:00Z"],
            ["point": "10.2°, -30.0°", "time": "9999-01-01T00:00:00Z"]
        ]]
        let result = TimelineParsing.segmentPoints(segment)
        #expect(result.points.count == 1 && result.skipped == 2)
    }

    @Test func importErrorsReadAsPlainSentences() {
        let all: [TimelineImportError] = [.malformed("x"), .truncated, .noTimelineData]
        for error in all {
            let text = error.localizedDescription
            #expect(!text.contains("TrackexImport") && !text.contains("operation couldn"))
            #expect(text.hasSuffix("."))
        }
    }

    @Test func semanticSegmentsImportPathsOnly() async throws {
        let sink = CountingSink()
        let report = try await TimelineImporter(sink: sink).importFile(at: TimelineFixtures.semantic)
        // 5 + 2 path points; the bad path point, the visit segment and the string entry are unknown.
        #expect(report.pointsRead == 7)
        #expect(report.unknownEntries == 3)
        #expect(sink.commits == 2)
    }

    @Test func segmentTimesKeepOffsetsAndFirstPointBreaks() throws {
        let object = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: TimelineFixtures.semantic)) as? [String: Any])
        let segments = try #require(object["semanticSegments"] as? [Any]).map { $0 as? [String: Any] ?? [:] }
        let first = TimelineParsing.segmentPoints(segments[0])
        #expect(first.points.count == 5 && first.skipped == 1)
        #expect(first.points[0].breakBefore && !first.points[1].breakBefore)
        #expect(first.points[0].utcOffsetMinutes == 60)
        #expect(first.points[0].timestamp == Date(timeIntervalSince1970: 1_772_438_400))
        let relative = TimelineParsing.segmentPoints(segments[2])
        #expect(relative.points.count == 2 && relative.skipped == 0)
        #expect(relative.points[1].timestamp.timeIntervalSince(relative.points[0].timestamp) == 60)
        #expect(relative.points[0].latitude == 10.1)
        #expect(TimelineParsing.segmentPoints(segments[1]).skipped == 1)
    }

    @Test func timestampsParseOffsetsAndRefuseJunk() throws {
        let plus = try #require(TimelineParsing.parseISO8601("2026-03-01T13:30:00+01:30"))
        #expect(plus.offsetMinutes == 90 && plus.date == Date(timeIntervalSince1970: 1_772_366_400))
        let minus = try #require(TimelineParsing.parseISO8601("2026-03-01T07:00:00-0500"))
        #expect(minus.offsetMinutes == -300 && minus.date == Date(timeIntervalSince1970: 1_772_366_400))
        #expect(TimelineParsing.parseISO8601("2026-03-01T12:00:00") == nil)
        #expect(TimelineParsing.parseISO8601("2026-13-01T12:00:00Z") == nil)
        #expect(TimelineParsing.parseISO8601("2026-03-01T12:00:00+25:00") == nil)
        #expect(TimelineParsing.parseISO8601("2026-03-01T12:00:00Zjunk") == nil)
        #expect(TimelineParsing.parseCoordinate("91.0°, 0.0°") == nil)
        #expect(TimelineParsing.parseCoordinate("1,2,3") == nil)
    }

    @Test func bareArrayExportIsReadAsSegments() async throws {
        let dir = try TempDirectory()
        let url = try dir.file("legacy.json", """
            [{"startTime":"2026-03-02T09:00:00Z","timelinePath":[{"point":"geo:10,-30","durationMinutesOffsetFromStartTime":"0"}]}]
            """)
        let report = try await TimelineImporter(sink: CountingSink()).importFile(at: url)
        #expect(report.pointsRead == 1)
    }

    @Test func streamHandlesStringsWithBracketsEscapesAndChunkBoundaries() throws {
        let dir = try TempDirectory()
        let text = """
            {"rawSignals":[{"a":"]}\\"[{"}],"locations":[ {"note":"} ] \\\\","latitudeE7":1,"longitudeE7":2,
            "timestamp":"2026-03-01T12:00:00Z"} ,
            {"latitudeE7":3,"longitudeE7":4,"timestamp":"2026-03-01T12:00:01Z"}],"tail":{"x":[1,2,{"y":"z"}]}}
            """
        let url = try dir.file("tricky.json", text)
        for chunk in [1, 2, 3, 7, 64, 1 << 20] {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var stream = TimelineJSONStream(handle: handle, chunkSize: chunk)
            var elements: [Data] = []
            while let (section, bytes) = try stream.next() {
                #expect(section == .locations)
                elements.append(bytes)
            }
            #expect(elements.count == 2, "chunk \(chunk)")
            let first = try #require(try JSONSerialization.jsonObject(with: elements[0]) as? [String: Any])
            #expect(first["note"] as? String == "} ] \\", "chunk \(chunk)")
        }
    }

    @Test(arguments: [
        ("truncated", #"{"locations":[{"latitudeE7":1,"longi"#),
        ("truncatedArray", #"{"locations":[{"latitudeE7":1}"#),
        ("empty", ""),
        ("notJSON", "hello"),
        ("badSeparator", #"{"locations":[{"a":1} {"a":2}]}"#),
        ("badValue", #"{"locations":[,]}"#),
        ("badMember", #"{locations:[]}"#)
    ])
    func brokenFilesThrow(name: String, text: String) async throws {
        let dir = try TempDirectory()
        let url = try dir.file("\(name).json", text)
        await #expect(throws: TimelineImportError.self) {
            _ = try await TimelineImporter(sink: CountingSink()).importFile(at: url)
        }
    }

    @Test func fileWithoutTimelineSectionIsRefused() async throws {
        let dir = try TempDirectory()
        let url = try dir.file("other.json", #"{"settings":{"a":[1,2]}}"#)
        await #expect(throws: TimelineImportError.noTimelineData) {
            _ = try await TimelineImporter(sink: CountingSink()).importFile(at: url)
        }
    }

    @Test func missingFileThrows() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).json")
        await #expect(throws: (any Error).self) {
            _ = try await TimelineImporter(sink: CountingSink()).importFile(at: url)
        }
    }

    @Test func emptyLocationsArrayImportsNothing() async throws {
        let dir = try TempDirectory()
        let url = try dir.file("empty.json", #"{"locations":[]}"#)
        let report = try await TimelineImporter(sink: CountingSink()).importFile(at: url)
        #expect(report == TimelineImportReport())
    }
}

/// `Repeat`: the second import of a file adds nothing, and nothing inside the zone is stored.
@Suite struct TimelineRepeatTests {
    private func store() async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        try await store.zoneStore.save(Zone(id: UUID(), name: "Test", circle: TimelineFixtures.zone))
        return store
    }

    private func check(_ url: URL, expectedRead: Int) async throws {
        let store = try await store()
        let importer = TimelineImporter(sink: store.pointSink, batchSize: 3)
        let first = try await importer.importFile(at: url)
        #expect(first.pointsRead == expectedRead)
        #expect(first.stored > 0)
        let afterFirst = try await store.pendingPoints()
        #expect(afterFirst.count == first.stored)
        let zones = ZoneSet(circles: [TimelineFixtures.zone])
        #expect(afterFirst.allSatisfy { !zones.contains($0) })
        #expect(afterFirst.allSatisfy { $0.source == .timeline })

        let second = try await importer.importFile(at: url)
        #expect(second.stored == 0)
        #expect(second.duplicates > 0)
        #expect(try await store.pendingPoints() == afterFirst)
    }

    @Test func repeatRecords() async throws {
        let store = try await store()
        let importer = TimelineImporter(sink: store.pointSink, batchSize: 3)
        let first = try await importer.importFile(at: TimelineFixtures.records)
        #expect(first.droppedInZone == 3)
        try await check(TimelineFixtures.records, expectedRead: 9)
    }

    @Test func repeatSemanticSegments() async throws {
        // The zone sits on the first segment's path (45 m north), so points fall inside it.
        let store = try await store()
        let importer = TimelineImporter(sink: store.pointSink)
        let first = try await importer.importFile(at: TimelineFixtures.semantic)
        #expect(first.droppedInZone == 3)
        try await check(TimelineFixtures.semantic, expectedRead: 7)
    }
}
