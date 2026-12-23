import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// What the database file still holds of a deleted point. Synthetic positions only.
@Suite struct DeletedDataErasureTests {
    private let point = makePoint(0, metresNorth: 1234)

    /// The latitude as SQLite stores it: eight bytes, big-endian.
    private func holdsLatitude(_ path: String) throws -> Bool {
        let pattern = withUnsafeBytes(of: point.latitude.bitPattern.bigEndian) { Data($0) }
        return try Data(contentsOf: URL(fileURLWithPath: path)).range(of: pattern) != nil
    }

    private func version(_ store: PhoneStore) throws -> Int? {
        try store.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") }
    }

    @Test func aDeletedPointIsOverwrittenInTheFile() async throws {
        let database = try TempDatabase()
        let store = try database.open()
        _ = try await store.pointSink.commit([point], origin: .phone, endOfStream: true)
        #expect(try holdsLatitude(database.path))
        _ = try await store.deleteLocally(.day(day1))
        #expect(try !holdsLatitude(database.path))
    }

    /// A store as an earlier build left it: the point deleted, its bytes still in the free space.
    private func leaveDeletedPoint(at path: String) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA secure_delete = OFF") }
        try Schema.migrator.migrate(queue)
        try queue.write { db in _ = try PointRows.insert(point, db) }
        try queue.write { db in try db.execute(sql: "DELETE FROM point") }
        try queue.close()
        #expect(try holdsLatitude(path))
    }

    @Test func aStoreFromAnEarlierBuildIsRewrittenOnce() throws {
        let database = try TempDatabase()
        try leaveDeletedPoint(at: database.path)
        let store = try database.open()
        #expect(try !holdsLatitude(database.path))
        #expect(try version(store) == PhoneStore.erasedVersion)
    }

    @Test func aStoreOverTheLimitIsLeftForLater() throws {
        let database = try TempDatabase()
        try leaveDeletedPoint(at: database.path)
        let queue = try DatabaseQueue(path: database.path, configuration: PhoneStore.configuration())
        PhoneStore.overwriteFreeSpace(queue, createdNow: false, limit: 0)
        #expect(try holdsLatitude(database.path))
        #expect(try queue.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") } == 0)
    }
}
