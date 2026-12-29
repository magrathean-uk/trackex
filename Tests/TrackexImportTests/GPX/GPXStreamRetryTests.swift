import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexImport
@testable import TrackexStore

/// #77: a GPX import stopped one point after its first block, then another file of the same name and track, then the
/// first one again. Synthetic coordinates only.
@Suite struct GPXStreamRetryTests {
    private static let count = GPXImporter.pointsPerBlock + 1

    enum Interruption: CaseIterable {
        /// The app ends after the first commit: its last point is only held in the stream's filter state.
        case appEnded
        /// The second block fails and the track is ended, which stores the held point.
        case secondBlockFailed

        var stored: Int { self == .appEnded ? GPXImporter.pointsPerBlock - 1 : GPXImporter.pointsPerBlock }
    }

    /// What is imported under the same name before the retry, on another day.
    enum Between: CaseIterable {
        case nothing, threePoints, asManyPoints

        var count: Int? {
            switch self {
            case .nothing: nil
            case .threePoints: 3
            case .asManyPoints: GPXImporter.pointsPerBlock + 1
            }
        }
    }

    private static func file(_ count: Int = Self.count, start: TimeInterval = march1) -> Data {
        syntheticGPX([(start, count)])
    }

    private static func times(_ count: Int = Self.count, start: TimeInterval = march1) -> [Int64] {
        (0..<count).map { Int64(start + Double($0) * 10) * 1_000 }
    }

    private func importWhole(_ data: Data, into store: PhoneStore) async throws -> GPXImportSummary {
        try await GPXImporter(sink: store.pointSink.importSink(.gpx, title: "f.gpx"), utcOffsetMinutes: { _ in 0 })
            .importFile(data, fileID: "f.gpx")
    }

    /// The store opened again after the first import of `file()` was stopped.
    private func interrupted(_ how: Interruption, in directory: TempDirectory) async throws -> PhoneStore {
        let path = directory.url.appendingPathComponent("trackex.sqlite").path
        let store = try PhoneStore(path: path)
        let run = store.pointSink.importing(.gpx, title: "f.gpx").expecting(Self.count)
        let sink = FailingSecondCommit(run, andAfter: how == .appEnded)
        await #expect(throws: GPXPartialFailure.self) {
            _ = try await GPXImporter(sink: sink, utcOffsetMinutes: { _ in 0 }).importFile(Self.file(), fileID: "f.gpx")
        }
        #expect(try store.rowCount("filter_state") == (how == .appEnded ? 1 : 0))
        try store.close()
        return try PhoneStore(path: path)
    }

    /// The times of the points a run owns.
    private func owned(_ run: ImportRun, _ store: PhoneStore) async throws -> [Int64] {
        try await store.writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT t_ms FROM point WHERE import_id = ? ORDER BY t_ms", arguments: [run.id])
        }
    }

    private func storedTimes(_ store: PhoneStore) async throws -> [Int64] {
        try await store.pendingPoints().map(\.timestamp.storeMilliseconds).sorted()
    }

    @Test(arguments: Interruption.allCases, Between.allCases)
    func aRetryStoresTheWholeFileUnderItsOwnRuns(how: Interruption, between: Between) async throws {
        let directory = try TempDirectory()
        let store = try await interrupted(how, in: directory)
        let original = Self.times()
        let cutOff = try #require(try await store.importRuns().first)
        #expect(cutOff.completion == .unfinished && cutOff.expectedCount == Self.count)
        #expect(try await storedTimes(store) == Array(original.prefix(how.stored)))

        if let count = between.count {
            let start = march1 + 7 * 86_400
            let summary = try await importWhole(Self.file(count, start: start), into: store)
            #expect(summary.receipt.stored == count && summary.receipt.duplicates == 0)
            let runs = try await store.importRuns()
            let other = try #require(runs.first)
            #expect(try await owned(other, store) == Self.times(count, start: start))
            #expect(runs.map { $0.completion != .unfinished } == [true, false])
            // The buffered position of the first file went to no one.
            #expect(try await storedTimes(store).count == how.stored + count)
            #expect(try await store.undoImport(other.id) == count)
            #expect(try await storedTimes(store) == Array(original.prefix(how.stored)))
        }

        let again = try await importWhole(Self.file(), into: store)
        #expect(again.receipt.duplicates == how.stored && again.receipt.stored == Self.count - how.stored)
        #expect(again.receipt.droppedByTombstone == 0)
        #expect(try await storedTimes(store) == original)
        let runs = try await store.importRuns().filter { $0.undone == nil }
        #expect(runs.count == 2)
        #expect(runs.allSatisfy { $0.completion != .unfinished })
        let retry = try #require(runs.first), first = try #require(runs.last)
        #expect(try await owned(retry, store) == Array(original.dropFirst(how.stored)))
        #expect(try await owned(first, store) == Array(original.prefix(how.stored)))
        #expect(try store.rowCount("filter_state") == 0)
    }

    /// One point stored by the first run and the one after its first block are deleted before the retry.
    @Test(arguments: Interruption.allCases)
    func aRetryRevivesNoDeletedPoint(how: Interruption) async throws {
        let directory = try TempDirectory()
        let store = try await interrupted(how, in: directory)
        let points = try #require(try GPXImporter.parse(Self.file(), utcOffsetMinutes: { _ in 0 }).first)
        let deleted = [100, GPXImporter.pointsPerBlock - 1]
        for index in deleted {
            // The smallest area there is; the neighbours are about 11 m away.
            _ = try await store.deleteLocally(.area(ZoneCircle(centre: points[index].coordinate, radiusMetres: 10)))
        }
        var expected = Self.times()
        for index in deleted.reversed() { expected.remove(at: index) }

        for _ in 0..<2 {
            let again = try await importWhole(Self.file(), into: store)
            #expect(again.receipt.droppedByTombstone == deleted.count)
            #expect(try await storedTimes(store) == expected)
        }
        // Part of what the first run stored is gone, so nothing shows that the retried file is its own.
        #expect(try await store.importRuns().last?.completion == .unfinished)
    }
}
