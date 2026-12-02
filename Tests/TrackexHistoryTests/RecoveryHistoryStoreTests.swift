import Testing
import TrackexCore
@testable import TrackexHistory

@Suite struct RecoveryHistoryStoreTests {
    @Test func recoveryHoldAndLaterOfflineReadDoNotReturnPreRecoverySavedDays() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "before-recovery")])
        #expect(try await rig.history.days(from: day1, to: day10).value.count == 1)
        #expect(await rig.history.savedDays(from: day1, to: day10)?.value.count == 1)
        let held = HubError.server(status: 503, code: "history_unavailable")
        await rig.hub.setFailure(.recoveryHeld)
        await #expect(throws: held) { try await rig.history.days(from: day1, to: day10) }
        await rig.hub.markManagedHistoryKnown()
        await rig.hub.setFailure(.unreachable)
        let relaunched = rig.relaunched()
        #expect(await relaunched.savedDays(from: day1, to: day10) == nil)
        await #expect(throws: held) { try await relaunched.days(from: day1, to: day10) }
    }

    @Test func verifiedRecoveryReadsFreshPagesWithoutAnOldValidator() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "old-tag")])
        _ = try await rig.history.days(from: day1, to: day10)
        let current = HubRecoveryPosition(identity: "synthetic-hub", generation: 2, revision: 11)
        await rig.hub.setRecoveryPosition(current)
        await rig.hub.setDays([.init(nil, [summary(day2)], "next", "new"), .init("next", [summary(day10)], nil, "last")])
        let live = try await rig.history.days(from: day1, to: day10)
        #expect(live.value.map(\.date) == [day2, day10])
        #expect(await rig.hub.observedRecoveryPositions == [current, current])
        #expect(await rig.hub.requests.suffix(2).allSatisfy { $0.ifNoneMatch == nil })
        #expect(await rig.history.savedDays(from: day1, to: day10) == nil)
    }

    @Test func anInFlightManagedReadRestartsAfterItsGenerationChanges() async throws {
        let rig = try Rig()
        let old = HubRecoveryPosition(identity: "fixture", generation: 1, revision: 10)
        let current = HubRecoveryPosition(identity: "fixture", generation: 2, revision: 11)
        await rig.hub.setRecoveryPosition(old)
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "old")])
        await rig.hub.hold()
        let inFlight = Task { try await rig.history.days(from: day1, to: day10) }
        await rig.hub.waitUntilParked(1)
        await rig.hub.setRecoveryPosition(current)
        await rig.hub.setDays([.init(nil, [summary(day2)], nil, "current")])
        await rig.hub.release()
        let read = try await inFlight.value
        #expect(read.value.map(\.date) == [day2])
        #expect(await rig.hub.observedRecoveryPositions == [old, current])
    }
}
