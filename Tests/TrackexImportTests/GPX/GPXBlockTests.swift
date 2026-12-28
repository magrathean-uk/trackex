import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// A long track goes in as several commits. Synthetic coordinates only.
@Suite struct GPXBlockTests {
    private static let block = GPXImporter.pointsPerBlock
    private static let count = 2 * block + 500

    private func parsed() throws -> [Point] {
        try #require(try GPXImporter.parse(syntheticGPX([(march1, Self.count)]), utcOffsetMinutes: { _ in 0 }).first)
    }

    private func makeImporter(_ sink: any PointSink) -> GPXImporter { GPXImporter(sink: sink, utcOffsetMinutes: { _ in 0 }) }

    /// Zones that hide the first point of a block and the points on both sides of the next boundary.
    @Test func theBlocksStoreWhatTheWholeTrackWould() async throws {
        let points = try parsed()
        let zones = [(Self.block, 10.0), (2 * Self.block, 60.0)].map { index, radius in
            Zone(id: UUID(), name: "Z", circle: ZoneCircle(centre: points[index].coordinate, radiusMetres: radius))
        }
        let whole = try PhoneStore.inMemory(), blocks = try PhoneStore.inMemory()
        for zone in zones {
            try await whole.zoneStore.save(zone)
            try await blocks.zoneStore.save(zone)
        }
        let expected = try await whole.pointSink.commit(points, origin: .gpx(routeID: "f#0"), endOfStream: true)
        let log = GPXProgressLog()
        let summary = try await makeImporter(blocks.pointSink)
            .importFile(syntheticGPX([(march1, Self.count)]), fileID: "f") { log.add($0) }
        #expect(summary.receipt == expected)
        #expect(expected.droppedInZone > 1)
        let stored = try await blocks.pendingPoints()
        let reference = try await whole.pendingPoints()
        #expect(stored == reference)
        #expect(log.all.map(\.done) == [0, Self.block, 2 * Self.block, Self.count])
    }

    @Test func aCancelInsideATrackStopsAfterTheBlockAndImportingAgainAddsTheRest() async throws {
        let store = try PhoneStore.inMemory()
        let data = syntheticGPX([(march1, Self.count)])
        let box = ImportTaskBox()
        let sink = store.pointSink.importSink(.gpx, title: "f.gpx")
        let importer = makeImporter(sink)
        let task = Task { () throws -> GPXImportSummary in
            while box.task == nil { await Task.yield() }
            return try await importer.importFile(data, fileID: "f.gpx") { if $0.done > 0 { box.task?.cancel() } }
        }
        box.task = task
        let summary = try await task.value
        #expect(summary.cancelled && summary.tracksImported == 0 && summary.pointsDone == Self.block)
        #expect(summary.receipt.stored == Self.block, "the point held for the next block is stored too")
        #expect(try await store.pendingPoints().count == Self.block)
        let cutOff = try #require(try await store.importRuns().first)
        #expect(cutOff.completion == .unfinished && cutOff.expectedCount == Self.count)

        let again = try await makeImporter(store.pointSink.importSink(.gpx, title: "f.gpx")).importFile(data, fileID: "f.gpx")
        #expect(again.receipt.duplicates == Self.block && again.receipt.stored == Self.count - Self.block)
        let runs = try await store.importRuns()
        #expect(runs.map(\.pointCount) == [Self.count - Self.block, Self.block])
        #expect(runs.allSatisfy { $0.completion != .unfinished })
        // The second import carries on the line the first one left, without a break where it was cut off.
        #expect(again.overlappingPoints == 0)
        let points = try await store.pendingPoints()
        #expect(RouteSegments.split(points).count == 1)
    }

    /// #77: another recording saved under the same file name, with as many points, leaves the cut off run as it is.
    @Test func anotherFileOfTheSameNameAndLengthLeavesTheCutOffRunUnfinished() async throws {
        let store = try PhoneStore.inMemory()
        let data = syntheticGPX([(march1, Self.count)])
        func importer() -> GPXImporter { makeImporter(store.pointSink.importSink(.gpx, title: "f.gpx")) }
        let box = ImportTaskBox()
        let first = importer()
        let task = Task { () throws -> GPXImportSummary in
            while box.task == nil { await Task.yield() }
            return try await first.importFile(data, fileID: "f.gpx") { if $0.done > 0 { box.task?.cancel() } }
        }
        box.task = task
        #expect(try await task.value.cancelled)

        let other = try await importer().importFile(
            syntheticGPX([(march1 + 7 * 86_400, Self.count)]), fileID: "f.gpx")
        #expect(other.parsedPoints == Self.count && !other.cancelled)
        #expect(try await store.importRuns().map { $0.completion == .unfinished } == [false, true])
        _ = try await importer().importFile(data, fileID: "f.gpx")
        #expect(try await store.importRuns().allSatisfy { $0.completion != .unfinished })
    }

    @Test func aFailureInsideATrackReportsThePointsOfItsBlocks() async throws {
        let store = try PhoneStore.inMemory()
        let importer = makeImporter(FailingSecondCommit(store.pointSink))
        do {
            _ = try await importer.importFile(syntheticGPX([(march1, Self.count)]), fileID: "f")
            Issue.record("Expected the second block to fail")
        } catch let error as GPXPartialFailure {
            #expect(error.tracksImported == 0 && error.tracks == 1)
            #expect(error.receipt.stored == Self.block)
            #expect(try await store.pendingPoints().count == Self.block)
        }
    }

    /// A zone saved while a track goes in stops it before the next block.
    @Test func aZoneSavedInsideATrackStopsTheImport() async throws {
        let store = try PhoneStore.inMemory()
        let points = try parsed()
        let zone = Zone(id: UUID(), name: "Z", circle: ZoneCircle(
            centre: points[Self.count - 1].coordinate, radiusMetres: 50))
        let sink = CancellingSink(store.pointSink, after: 1) { _ = try? await store.zoneStore.save(zone) }
        let plan = try await makeImporter(sink).prepare(
            syntheticGPX([(march1, Self.count)]), fileID: "f", previewer: store.pointSink)
        let summary = try await makeImporter(sink).importPlan(plan, checkingWith: store.pointSink)
        #expect(summary.rulesChanged && summary.tracksImported == 0 && summary.pointsDone == Self.block)
        #expect(try await store.pendingPoints().count == Self.block)
    }

    @Test func aWholeHealthRunIsListedAsFinished() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let sink = store.pointSink
        let importer = HealthRouteImporter(
            source: health, state: store, sink: sink, utcOffsetMinutes: { _ in 60 },
            runSink: { sink.importSink(.health, title: "Health workouts") })
        _ = try await importer.run()
        let run = try #require(try await store.importRuns().first)
        #expect(run.completion != .unfinished && run.completion != .unknown)
    }
}

private actor FailingSecondCommit: PointSink {
    let sink: any PointSink
    var commits = 0
    init(_ sink: any PointSink) { self.sink = sink }
    func ackedSeq(installID: UUID) async throws -> Int { 0 }
    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        commits += 1
        if commits == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        return try await sink.commit(points, origin: origin, endOfStream: endOfStream)
    }
}
