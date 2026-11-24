import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// #25: two import runs that stored the same key (the first copy deleted before upload, the second filed on
/// another local day after an offset change) each name it in their own undo.
@Suite struct ImportUndoSharedKeyTests {
    @Test func bothUndosNameASharedKeyAndTheScrubFollowsTheLaterUndo() async throws {
        let store = try PhoneStore.inMemory()
        let first = track(from: 0, count: 3, source: .gpx)
        _ = try await store.pointSink.importing(.gpx, title: "first.gpx")
            .commit(first, origin: .gpx(routeID: "f#0"), endOfStream: true)
        _ = try await store.deleteLocally(.day(day1))
        // The same instants at UTC+14 fall on day 2, which no tombstone covers.
        let second = first.map { point -> Point in
            var p = point
            p.utcOffsetMinutes = 14 * 60
            return p
        }
        #expect(second[0].day == day2)
        let receipt = try await store.pointSink.importing(.gpx, title: "second.gpx")
            .commit(second, origin: .gpx(routeID: "s#0"), endOfStream: true)
        #expect(receipt.stored == 3)
        let runs = try await store.importRuns()
        let older = try #require(runs.first { $0.title == "first.gpx" })
        let newer = try #require(runs.first { $0.title == "second.gpx" })

        try await store.undoImport(older.id)
        try await store.undoImport(newer.id)
        let undos = try await store.operations().filter { if case .undoImport = $0.kind { true } else { false } }
        #expect(undos.count == 2)
        let keys = first.map(\.timestamp.storeMilliseconds)
        let olderKeys = try #require(try await store.undoKeys(operation: undos[0].id))
        let newerKeys = try #require(try await store.undoKeys(operation: undos[1].id))
        #expect(olderKeys.timestamps.map(\.storeMilliseconds) == keys)
        #expect(newerKeys.timestamps.map(\.storeMilliseconds) == keys)
        #expect(olderKeys.run != newerKeys.run)

        // Claims go in queue order (#28): settle the day delete queued ahead of the undos first.
        for operation in try await store.operations() {
            if case .undoImport = operation.kind { break }
            try await store.markInFlight(operation.id)
            try await store.acknowledgeDelete(operation.id, hubDeleted: 0)
        }
        // The hub keeps the newer run's rows for the older undo: the keys stay unconfirmed until the newer one.
        try await store.markInFlight(undos[0].id)
        try await store.acknowledgeDelete(undos[0].id, hubDeleted: 0, hubKept: 3)
        #expect(try await store.historyUndoneKeys(on: day1).allSatisfy { $0.confirmedAt == nil })
        try await store.markInFlight(undos[1].id)
        try await store.acknowledgeDelete(undos[1].id, hubDeleted: 3, hubKept: 0)
        let scrubbed = try await store.historyUndoneKeys(on: day1)
        #expect(scrubbed.count == 3 && scrubbed.allSatisfy { $0.confirmedAt != nil })
    }
}
