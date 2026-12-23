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
        try await other.finishImportRun()
        #expect(try await opened.importRuns().first?.completion == .unfinished)
        let again = opened.pointSink.importing(.gpx, title: "a.gpx").expecting(6)
        try await commit(0..<6, of: points, through: again)
        try await again.finishImportRun()
        let completions = try await opened.importRuns().map(\.completion)
        #expect(completions == [.finished(TestClock().now), .finished(TestClock().now)])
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
