import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// IMP-12 follow-ups: several files stop at the first that does not go in whole, each file and each
/// Health run is one import run, and an undo removes only that run. Synthetic coordinates only.
@Suite struct ImportUndoFlowTests {
    @Test func aFailedFileStopsTheFilesAfterIt() async throws {
        var started: [Int] = []
        let result = await GPXImportQueue.run(["a.gpx", "b.gpx", "c.gpx"], isCancelled: { false }, commit: { index in
            started.append(index)
            return index == 1 ? .failed : .imported
        })
        #expect(started == [0, 1])
        #expect(result.imported == ["a.gpx"])
        #expect(result.stoppedAt == 1)
        #expect(result.stop == .failed)
        #expect(result.notStarted == 1)
    }

    @Test func staleAndCancelledFilesStopTooAndAllGoodFilesGoIn() async throws {
        let stale = await GPXImportQueue.run(["a", "b"], isCancelled: { false }, commit: { _ in .stale })
        #expect(stale.imported.isEmpty)
        #expect(stale.stop == .stale)
        #expect(stale.notStarted == 1)
        var calls = 0
        let cancelled = await GPXImportQueue.run(["a", "b", "c"], isCancelled: { calls >= 1 }, commit: { _ in
            calls += 1
            return .imported
        })
        #expect(cancelled.imported == ["a"])
        #expect(cancelled.stoppedAt == 1)
        #expect(cancelled.stop == .cancelled)
        #expect(cancelled.notStarted == 2)
        let all = await GPXImportQueue.run(["a", "b"], isCancelled: { false }, commit: { _ in .imported })
        #expect(all.imported == ["a", "b"])
        #expect(all.stoppedAt == nil)
    }

    /// The overlapping second file's preview counted the first file's points as duplicates; when the first
    /// fails, the second is not committed, so nothing is stored that the owner was shown as a duplicate.
    @Test func overlappingFilesAfterAFailureAreNotCommitted() async throws {
        let store = try PhoneStore.inMemory()
        let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
        var seen: Set<StoredPointKey> = []
        let first = try await importer.prepare(
            syntheticGPX([(march1, 12)]), fileID: "a.gpx", previewer: store.pointSink, seen: &seen)
        let second = try await importer.prepare(
            syntheticGPX([(march1, 4)]), fileID: "b.gpx", previewer: store.pointSink, seen: &seen)
        #expect(second.preview.receipt.duplicates == 4)
        let plans = [first, second]
        let result = await GPXImportQueue.run(plans.map(\.fileID), isCancelled: { false }, commit: { index in
            // The first file's commit fails (as on a full disk); a second commit would store its points.
            if index == 0 { return .failed }
            do {
                _ = try await importer.importPlan(plans[index], checkingWith: store.pointSink)
                return .imported
            } catch {
                return .failed
            }
        })
        #expect(result.stop == .failed)
        #expect(try await store.pendingPoints().isEmpty)
    }

    @Test func eachFileIsOneImportRunAndUndoRemovesOnlyIt() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(
            [Point(timestamp: Date(timeIntervalSince1970: march1 + 30), utcOffsetMinutes: 0, latitude: 10, longitude: -30,
                   altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: .phone, event: nil)],
            origin: .phone, endOfStream: true)
        var plans: [GPXImportPlan] = []
        var seen: Set<StoredPointKey> = []
        for (name, start) in [("a.gpx", march1), ("b.gpx", march1 + 3_600)] {
            let importer = GPXImporter(sink: store.pointSink, utcOffsetMinutes: { _ in 0 })
            plans.append(try await importer.prepare(
                syntheticGPX([(start, 6), (start + 600, 3)]), fileID: name, previewer: store.pointSink, seen: &seen))
        }
        for plan in plans {
            let importer = GPXImporter(sink: store.pointSink.importSink(.gpx, title: plan.fileID), utcOffsetMinutes: { _ in 0 })
            _ = try await importer.importPlan(plan, checkingWith: store.pointSink)
        }
        let runs = try await store.pointSink.importRuns(limit: 10)
        #expect(runs.map(\.title) == ["b.gpx", "a.gpx"])
        #expect(runs.map(\.pointCount) == [9, 9])

        try await store.pointSink.undoImport(try #require(runs.last).id)
        let left = try await store.pendingPoints()
        #expect(left.filter { $0.source == .gpx }.count == 9)
        #expect(left.filter { $0.source == .phone }.count == 1)
        #expect(left.filter { $0.source == .gpx }.allSatisfy { $0.timestamp.timeIntervalSince1970 >= march1 + 3_600 })
    }

    @Test func eachHealthRunIsOneImportRun() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let sink = store.pointSink
        let importer = HealthRouteImporter(
            source: health, state: store, sink: sink, utcOffsetMinutes: { _ in 60 },
            runSink: { sink.importSink(.health, title: "Health workouts") })
        _ = try await importer.run()
        health.save(UUID(), healthRoute(count: 4, start: healthStart.addingTimeInterval(3_600)))
        _ = try await importer.run()
        let runs = try await store.pointSink.importRuns(limit: 10)
        #expect(runs.map(\.pointCount) == [4, 6])
        #expect(runs.allSatisfy { $0.source == .health })
    }
}
