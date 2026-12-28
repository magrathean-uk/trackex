import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// Whether an import went in whole, as the list of imports says it after a relaunch.
@Suite struct ImportRunCompletionTests {
    private func commit(_ range: Range<Int>, of points: [Point], through sink: GRDBPointSink) async throws {
        _ = try await sink.commit(Array(points[range]), origin: .gpx(routeID: "a#0"), endOfStream: true)
    }

    @Test func aRunIsUnfinishedUntilItsImportSaysItIsWhole() async throws {
        let database = try TempDatabase()
        let points = track(from: 0, count: 6, source: .gpx)
        do {
            let opened = try database.open()
            let cutOff = opened.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
            try await commit(0..<4, of: points, through: cutOff)
            try opened.close()
        }
        let opened = try database.open()
        let run = try #require(try await opened.importRuns().first)
        #expect(run.completion == .unfinished)
        #expect(run.pointCount == 4 && run.expectedCount == 6)

        // Another file of the same name does not hold what this one left out; the same file does.
        let other = opened.pointSink.importing(.gpx, title: "a.gpx").expecting(2)
        try await other.finishImportRun(reading: [Array(points[4..<6])])
        #expect(try await opened.importRuns().first?.completion == .unfinished)
        let again = opened.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
        try await commit(0..<6, of: points, through: again)
        try await again.finishImportRun(reading: [points])
        let completions = try await opened.importRuns().map(\.completion)
        #expect(completions == [.finished(TestClock().now), .finished(TestClock().now)])
    }

    /// A run of `a.gpx` cut off after four of its six points, in a database closed and opened again.
    private func cutOff(_ points: [Point], in database: TempDatabase) async throws -> PhoneStore {
        let opened = try database.open()
        let sink = opened.pointSink.importing(.gpx, title: "a.gpx").expecting(points.count)
        try await commit(0..<4, of: points, through: sink)
        try opened.close()
        return try database.open()
    }

    private func completions(_ store: PhoneStore) async throws -> [Bool] {
        try await store.importRuns().map { $0.completion != .unfinished }
    }

    /// #77: another file with the same name and as many points says nothing about what the first one left out.
    @Test func aDifferentFileOfTheSameNameAndCountLeavesTheRunUnfinished() async throws {
        let database = try TempDatabase()
        let points = track(from: 0, count: 6, source: .gpx)
        var moved = points
        for index in moved.indices { moved[index].longitude += 0.001 }
        // Another day, the same times elsewhere, and a file that shares all but one of the stored points.
        let files = [
            track(from: 5_000, count: 6, source: .gpx), moved,
            [makePoint(-10, source: .gpx)] + points[1...]
        ]
        let opened = try await cutOff(points, in: database)
        for file in files {
            let sink = opened.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
            try await commit(0..<6, of: file, through: sink)
            try await sink.finishImportRun(reading: [file])
            #expect(try await completions(opened).last == false)
        }
        try opened.close()
        let reopened = try database.open()
        let first = try #require(try await reopened.importRuns().last)
        #expect(first.completion == .unfinished && first.pointCount == 4 && first.expectedCount == 6)
        // The file itself, chosen at last, completes its run and no other.
        let again = reopened.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
        try await commit(0..<6, of: points, through: again)
        try await again.finishImportRun(reading: [points])
        #expect(try await completions(reopened).allSatisfy { $0 })
    }

    /// The first run stored everything but was ended before it could say so: the retry adds no point and has no row.
    @Test func aRetryWithNothingNewCompletesTheRun() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 6, source: .gpx)
        try await commit(0..<6, of: points, through: store.pointSink.importing(.gpx, title: "a.gpx").expecting(6))
        #expect(try await completions(store) == [false])
        let again = store.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
        try await commit(0..<6, of: points, through: again)
        try await again.finishImportRun(reading: [Array(points[0..<3]), Array(points[3..<6])])
        #expect(try await completions(store) == [true])
    }

    /// A zone in force for the first run left rim points that no file holds; it is gone when the file is chosen again.
    @Test func aRetryUnderChangedZonesCompletesTheRun() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 6, source: .gpx)
        let zone = Zone(id: UUID(), name: "Edge", circle: ZoneCircle(centre: points[2].coordinate, radiusMetres: 10))
        try await store.zoneStore.save(zone)
        try await commit(0..<4, of: points, through: store.pointSink.importing(.gpx, title: "a.gpx").expecting(6))
        #expect(try await store.pendingPoints().contains(where: \.synthetic))
        try await store.zoneStore.remove(id: zone.id)
        let again = store.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
        try await commit(0..<6, of: points, through: again)
        try await again.finishImportRun(reading: [points])
        #expect(try await completions(store) == [true, true])
    }

    /// With the stored points deleted since, the times kept for the undo still tell the file from another.
    @Test func aRunWhosePointsWereDeletedIsComparedByItsTimes() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 6, source: .gpx)
        try await commit(0..<4, of: points, through: store.pointSink.importing(.gpx, title: "a.gpx").expecting(6))
        _ = try await store.deleteLocally(.day(day1))
        let unlike = track(from: 5_000, count: 6, source: .gpx)
        try await store.pointSink.importing(.gpx, title: "a.gpx").expecting(6).finishImportRun(reading: [unlike])
        #expect(try await completions(store) == [false])
        try await store.pointSink.importing(.gpx, title: "a.gpx").expecting(6).finishImportRun(reading: [points])
        #expect(try await completions(store) == [true])
    }

    /// Completing a run changes only its finish time: each run keeps its own points, and each undo its own keys.
    @Test func completingARunMovesNoPointBetweenRuns() async throws {
        let store = try PhoneStore.inMemory()
        let points = track(from: 0, count: 6, source: .gpx)
        try await commit(0..<4, of: points, through: store.pointSink.importing(.gpx, title: "a.gpx").expecting(6))
        let again = store.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
        try await commit(0..<6, of: points, through: again)
        try await again.finishImportRun(reading: [points])
        let runs = try await store.importRuns()
        #expect(runs.map(\.pointCount) == [2, 4])
        #expect(try await store.undoImport(try #require(runs.last).id) == 4)
        #expect(try await store.pendingPoints().map(\.timestamp) == points[4...].map(\.timestamp))
    }

    @Test func theNextWholeHealthRunAddsWhatAnEarlierOneLeftOut() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.importing(.health, title: "Health workouts")
            .commit(track(from: 0, count: 4, source: .health), origin: .health(routeID: "a"), endOfStream: true)
        #expect(try await store.importRuns().first?.completion == .unfinished)
        try await store.pointSink.importing(.health, title: "Health workouts").finishImportRun()
        #expect(try await store.importRuns().first?.completion != .unfinished)
    }
}
