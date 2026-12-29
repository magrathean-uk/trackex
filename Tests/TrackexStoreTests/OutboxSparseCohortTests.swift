import Foundation
import GRDB
import SQLite3
import Testing
import TrackexCore
@testable import TrackexStore

/// The SQL effort of forming a managed upload when little waits among much that was uploaded. Effort is counted in
/// SQLite instructions, not time. Synthetic positions only.
@Suite struct OutboxSparseCohortTests {
    enum Shape: String, CaseIterable {
        /// One old row stranded below the uploaded history, a few new ones above it.
        case stranded
        /// The same with an import as the stranded row, so the live read starts above it.
        case strandedImport
        /// Legacy rows with no position around a positioned history.
        case strandedLegacy
        /// Another cohort's waiting import ahead of the rows of the anchor's cohort.
        case otherBacklog
        /// The control: everything still waits.
        case dense
    }

    struct Work {
        var found: [Int64]
        var steps: Int
    }

    private static let limit = 10

    private static func position(_ revision: UInt64) -> HubRecoveryPosition {
        HubRecoveryPosition(identity: "synthetic-hub", generation: 1, revision: revision)
    }

    /// Point ids are 1 to `size`.
    private func store(_ shape: Shape, size: Int) async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            for id in 1...size {
                let newest = id > size - 3
                let waits = shape == .dense || shape == .otherBacklog || id == 1 || newest
                let imported = (shape == .strandedImport && id == 1) || (shape == .otherBacklog && !newest)
                let point = makePoint(Double(id), metresNorth: Double(id), source: imported ? .gpx : .phone)
                #expect(try PointRows.insert(point, db) == Int64(id))
                let revision: UInt64? = switch shape {
                case .strandedLegacy: waits ? nil : 5
                case .otherBacklog: newest ? 5 : 6
                default: 5
                }
                try ManagedInputRows.record(Int64(id), position: revision.map(Self.position), db)
                if waits {
                    try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
                }
            }
        }
        return store
    }

    /// Synchronous, so that the counter's pointer stays outside a `Sendable` closure.
    private func form(_ store: PhoneStore) throws -> Work {
        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        let found = try store.writer.write { db in
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, steps)
            defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            return try ManagedInputRows.formCohort(limit: Self.limit, liveScanWindow: 5, db)
        }
        return Work(found: found ?? [], steps: steps.pointee)
    }

    private func work(_ shape: Shape, size: Int, analyzed: Bool) async throws -> Work {
        let store = try await store(shape, size: size)
        if analyzed { try await store.writer.write { try $0.execute(sql: "ANALYZE") } }
        return try form(store)
    }

    private func expected(_ shape: Shape, size: Int) -> [Int64] {
        let newest = (size - 2...size).map(Int64.init)
        // The live rows of the window come first, then the oldest of the cohort.
        switch shape {
        case .dense: return (size - 4...size).map(Int64.init) + [1, 2, 3, 4, 5]
        case .strandedImport: return newest + [1]
        case .stranded, .strandedLegacy: return [1] + newest
        case .otherBacklog: return newest
        }
    }

    @Test(arguments: Shape.allCases, [false, true])
    func theEffortDoesNotGrowWithTheHistory(shape: Shape, analyzed: Bool) async throws {
        let short = try await work(shape, size: 200, analyzed: analyzed)
        let long = try await work(shape, size: 4000, analyzed: analyzed)
        #expect(short.found == expected(shape, size: 200))
        #expect(long.found == expected(shape, size: 4000))
        #expect(long.steps <= short.steps + 100, "\(shape) analyzed: \(analyzed), \(short.steps) to \(long.steps)")
    }
}
