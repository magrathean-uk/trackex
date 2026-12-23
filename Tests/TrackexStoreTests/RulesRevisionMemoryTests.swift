import Dispatch
import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// The rules revision the map and the Day ask for on the main thread comes from memory and follows every commit.
@Suite struct RulesRevisionMemoryTests {
    private let zone = Zone(
        id: UUID(uuidString: "0D9B7E52-6C1F-4B7A-9A55-1F0E6A7C2D31")!, name: "Buoy",
        circle: ZoneCircle(centre: Coordinate(latitude: north(5000), longitude: baseLon), radiusMetres: 150))

    @Test func theAnswerDoesNotWaitForAWriteUnderWay() async throws {
        let store = try PhoneStore.inMemory()
        let (began, begin) = AsyncStream<Void>.makeStream()
        let answered = DispatchSemaphore(value: 0)
        let write = Task.detached {
            try await store.writer.write { _ in
                begin.yield()
                // Gives up by itself, so a question that waits for this write fails the test instead of hanging it.
                return answered.wait(timeout: .now() + 5) == .success
            }
        }
        for await _ in began { break }
        _ = try store.rulesRevisionNow()
        answered.signal()
        #expect(try await write.value)
    }

    @Test func itIsTheStoredRevisionAfterEachChangeAndAfterOpeningAgain() async throws {
        let database = try TempDatabase()
        let store = try database.open()
        let opened = try store.rulesRevisionNow()
        try await store.zoneStore.save(zone)
        let saved = try store.rulesRevisionNow()
        #expect(saved > opened)
        _ = try await store.deleteLocally(.day(day1))
        let deleted = try store.rulesRevisionNow()
        #expect(deleted > saved)
        #expect(try await store.clipRules().revision == deleted)
        #expect(try database.open().rulesRevisionNow() == deleted)
    }

    @Test func aRolledBackDeletionLeavesIt() async throws {
        let database = try TempDatabase()
        let probe = FaultProbe(.tombstoneWritten)
        let store = try database.open(fault: probe.hook)
        let before = try store.rulesRevisionNow()
        await #expect(throws: InjectedAbort.self) { _ = try await store.deleteLocally(.day(day1)) }
        #expect(probe.didFire)
        #expect(try store.rulesRevisionNow() == before)
        #expect(try await store.clipRules().revision == before)
    }
}
