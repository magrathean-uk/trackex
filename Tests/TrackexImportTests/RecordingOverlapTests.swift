import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// Two recordings of one trip under one source: the one held stays, the other adds only what lies outside it, and the
/// distance is the trip's. Synthetic coordinates only: a walk north at 2.8 m/s, the second recording a few metres to
/// the side of the first.
@Suite struct RecordingOverlapTests {
    private struct Fix {
        var time: Date
        var latitude: Double
        var longitude: Double
    }

    private static let start = Date(timeIntervalSince1970: march1)
    private static let degreesPerSecond = 0.000_025

    /// One fix a second from `seconds` on. Where it is depends on the time alone, plus `east` degrees.
    private static func walk(from seconds: Double, count: Int, east: Double = 0) -> [Fix] {
        (0..<count).map { i in
            let t = seconds + Double(i)
            return Fix(time: start.addingTimeInterval(t), latitude: 10 + t * degreesPerSecond, longitude: -30 + east)
        }
    }

    private static func route(_ walk: [Fix]) -> [HealthRoutePoint] {
        walk.map { HealthRoutePoint(timestamp: $0.time, latitude: $0.latitude, longitude: $0.longitude) }
    }

    private static func gpx(_ tracks: [[Fix]]) -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Named types: without them the text can be read as a database statement, which also has `joined()`.
        let body: String = tracks.map { track -> String in
            let points: String = track.map { fix -> String in
                "<trkpt lat=\"\(fix.latitude)\" lon=\"\(fix.longitude)\"><time>\(iso.string(from: fix.time))</time></trkpt>"
            }.joined()
            return "<trk><trkseg>\(points)</trkseg></trk>"
        }.joined()
        return Data(("<?xml version=\"1.0\"?><gpx version=\"1.1\" creator=\"t\" "
            + "xmlns=\"http://www.topografix.com/GPX/1/1\">\(body)</gpx>").utf8)
    }

    /// The day's distance as the map and the hub count it.
    private static func metres(_ points: [Point]) -> Double {
        RouteSegments.split(points).reduce(0) { sum, line in
            sum + zip(line, line.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        }
    }

    /// Metres walked in `seconds`.
    private static func walked(_ seconds: Double) -> Double {
        seconds * degreesPerSecond * .pi / 180 * Contract.earthRadiusMetres
    }

    private func gpxImporter(_ store: PhoneStore) -> GPXImporter {
        GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
    }

    @Test func aSecondHealthRouteAddsOnlyWhatRunsOnAfterTheFirst() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), Self.route(Self.walk(from: 0, count: 120)))
        health.save(UUID(), Self.route(Self.walk(from: 60.5, count: 120, east: 0.000_05)))
        let importer = makeImporter(health, store)
        let preview = try await importer.preview(with: store.pointSink).preview
        #expect(preview.routes == 2 && preview.points == 240)
        #expect(preview.overlapping == 59 && preview.receipt.stored == 181)

        let report = try await importer.run()
        #expect(report.overlapping == 59 && report.stored == 181 && report.duplicates == 0)
        #expect(report.routesImported == 2 && report.anchorAdvanced)
        let points = try await store.pendingPoints()
        #expect(RouteSegments.split(points).map(\.count) == [120, 61])
        #expect(abs(Self.metres(points) - Self.walked(119 + 60)) < 2)

        // Offered again without the record of the first import: the same recordings, so nothing is new.
        let again = try await HealthRouteImporter(
            source: health, state: PhoneStore.inMemory(), sink: store.pointSink, utcOffsetMinutes: { _ in 60 }).run()
        #expect(again.stored == 0 && again.duplicates == 181 && again.overlapping == 59)
        #expect(try await store.pendingPoints() == points)
    }

    @Test func aRouteInsideAnotherIsLeftOutWholeInALaterRunToo() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), Self.route(Self.walk(from: 0, count: 120)))
        _ = try await makeImporter(health, store).run()
        let inside = UUID()
        health.save(inside, Self.route(Self.walk(from: 20.5, count: 60, east: 0.000_05)))
        let report = try await makeImporter(health, store).run()
        #expect(report.routesImported == 1 && report.stored == 0 && report.overlapping == 60)
        #expect(report.anchorAdvanced)
        #expect(try await store.isRouteImported(inside), "it is not read again at every run")
        let points = try await store.pendingPoints()
        #expect(abs(Self.metres(points) - Self.walked(119)) < 1)
    }

    @Test func overlappingGPXTracksAndFilesKeepOneLine() async throws {
        let store = try PhoneStore.inMemory()
        let first = Self.gpx([Self.walk(from: 0, count: 120), Self.walk(from: 30.5, count: 60, east: 0.000_05)])
        // Starts before the first file's track and ends after it.
        let second = Self.gpx([Self.walk(from: -20.5, count: 160, east: -0.000_05)])
        var seen = PreviewedPoints()
        let plans = [
            try await gpxImporter(store).prepare(first, fileID: "a.gpx", previewer: store.pointSink, seen: &seen),
            try await gpxImporter(store).prepare(second, fileID: "b.gpx", previewer: store.pointSink, seen: &seen)
        ]
        #expect(plans.map(\.preview.overlapping) == [60, 119])
        #expect(plans.map(\.preview.receipt.stored) == [120, 41])

        let log = GPXProgressLog()
        let a = try await gpxImporter(store).importPlan(plans[0], checkingWith: store.pointSink) { log.add($0) }
        #expect(a.receipt == plans[0].preview.receipt && a.overlappingPoints == 60)
        #expect(a.tracksImported == 2 && a.pointsDone == 180 && log.all.last?.done == 180)
        let b = try await gpxImporter(store).importPlan(plans[1], checkingWith: store.pointSink)
        #expect(b.receipt == plans[1].preview.receipt && b.overlappingPoints == 119)

        let points = try await store.pendingPoints()
        #expect(RouteSegments.split(points).map(\.count) == [21, 120, 20])
        #expect(abs(Self.metres(points) - Self.walked(20 + 119 + 19)) < 2)
    }

    /// Whole seconds in both files: every point of the second has the time of one of the first, in another place.
    @Test func theSameTimeInAnotherPlaceIsAnOverlapAndTheSamePlaceADuplicate() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await gpxImporter(store).importFile(Self.gpx([Self.walk(from: 0, count: 60)]), fileID: "a.gpx")
        let beside = Self.gpx([Self.walk(from: 30, count: 60, east: 0.000_05)])
        let other = try await gpxImporter(store).importFile(beside, fileID: "b.gpx")
        #expect(other.overlappingPoints == 30 && other.receipt == PointSinkReceipt(stored: 30))
        // The next leg of the same recording: it begins with the point the first ended on.
        let on = try await gpxImporter(store).importFile(Self.gpx([Self.walk(from: 89, count: 11, east: 0.000_05)]), fileID: "c.gpx")
        #expect(on.overlappingPoints == 0 && on.receipt == PointSinkReceipt(stored: 10, duplicates: 1))
        #expect(try await store.pendingPoints().count == 100)
    }

    /// An undone import holds nothing any more, so another recording of the trip comes in whole.
    @Test func anUndoneImportHidesNoOtherRecording() async throws {
        let store = try PhoneStore.inMemory()
        let sink = store.pointSink.importSink(.gpx, title: "a.gpx")
        _ = try await GPXImporter(sink: sink, utcOffsetMinutes: { _ in 0 })
            .importFile(Self.gpx([Self.walk(from: 0, count: 60)]), fileID: "a.gpx")
        try await store.undoImport(try #require(try await store.importRuns().first).id)
        let other = try await gpxImporter(store)
            .importFile(Self.gpx([Self.walk(from: 0.5, count: 60, east: 0.000_05)]), fileID: "b.gpx")
        #expect(other.overlappingPoints == 0 && other.receipt.stored == 60)
    }

    /// The held line has no break of its own where the new recording ends just before it.
    @Test func aRecordingThatEndsJustBeforeAHeldLineIsNotJoinedToIt() async throws {
        let store = try PhoneStore.inMemory()
        let held = Self.walk(from: 100, count: 10).map { fix in
            Point(timestamp: fix.time, utcOffsetMinutes: 0, latitude: fix.latitude, longitude: fix.longitude, altitude: nil,
                  horizontalAccuracy: -1, speed: -1, course: -1, source: .gpx)
        }
        _ = try await store.pointSink.commit(held, origin: .gpx(routeID: "held#0"), endOfStream: true)
        _ = try await gpxImporter(store).importFile(
            Self.gpx([Self.walk(from: 80.5, count: 15, east: 0.000_05)]), fileID: "b.gpx")
        let points = try await store.pendingPoints()
        #expect(RouteSegments.split(points).map(\.count) == [15, 10])
    }

    @Test func aLineOverAHeldPointIsCutThere() {
        func point(_ seconds: Double) -> Point {
            Point(timestamp: Self.start.addingTimeInterval(seconds), utcOffsetMinutes: 0, latitude: 10, longitude: -30,
                  altitude: nil, horizontalAccuracy: -1, speed: -1, course: -1, source: .gpx)
        }
        var alone = point(50)
        alone.breakBefore = true
        let cut = RecordingCut([point(45), point(55), point(65)], beside: [HeldRecordingPoint(alone)])
        #expect(cut.points.map(\.breakBefore) == [false, true, false])
        #expect(cut.overlapping == 0 && cut.lineStarts.isEmpty)
        // The rest of a recording cut off earlier goes on without a break.
        let rest = RecordingCut([point(50), point(55)], beside: [HeldRecordingPoint(alone)])
        #expect(rest.points.map(\.breakBefore) == [false, false] && rest.repeated.count == 1)
    }
}
