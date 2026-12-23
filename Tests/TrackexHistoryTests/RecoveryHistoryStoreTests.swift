import Foundation
import Synchronization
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

    /// The history of a managed hub stays withheld whatever failed, but only a recovery is called one.
    @Test func aFailedManagedReadNamesWhatFailed() async throws {
        let rig = try Rig()
        let log = HeldLog()
        let history = HistoryStore(
            hub: rig.hub, store: rig.store, cacheDirectory: rig.directory.url, clock: rig.clock.function, diagnostics: log)
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        let causes: [(ScriptedHub.Failure, HistoryCacheCause?)] = [
            (.unreachable, .unreachable), (.unauthorized, .unauthorized), (.pinMismatch, .pinMismatch), (.malformed, nil)
        ]
        for (failure, cause) in causes {
            await rig.hub.setFailure(failure)
            for _ in 0..<2 {
                await #expect(throws: HistoryHeld(cause: cause)) { try await history.days(from: day1, to: day10) }
            }
        }
        #expect(log.kinds == ["unreachable", "unauthorized", "pin_mismatch", "malformed_reply"], "once for each kind")

        await rig.hub.setFailure(.recoveryHeld)
        await #expect(throws: HubError.server(status: 503, code: "history_unavailable")) {
            try await history.days(from: day1, to: day10)
        }
        // The phone's own store fails: not the hub's doing, and still no history.
        await rig.hub.setFailure(nil)
        try rig.store.close()
        await #expect(throws: HistoryHeld(cause: nil)) { try await history.days(from: day1, to: day10) }
    }

    @Test func aManagedDayOutOfReachShowsThePhonesPointsWithTheRealCause() async throws {
        let rig = try Rig()
        let points = walk(on: day2, count: 3)
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        await rig.hub.setFailure(.unauthorized)
        let read = try await rig.history.day(day2)
        #expect(read.value.points == points)
        #expect(read.partial)
        #expect(read.cacheCause == .unauthorized)
        await #expect(throws: HistoryHeld(cause: .unauthorized)) { try await rig.history.day(day1) }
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

    @Test func aManagedDayHoldsThePointsNotUploadedYet() async throws {
        let rig = try Rig()
        let points = walk(on: day2)
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await rig.hub.setDay(day2, [.init(nil, Array(points.prefix(10)), nil, "p-1")])
        _ = try await rig.store.pointSink.commit(Array(points.dropFirst(10)), origin: .phone, endOfStream: true)
        let read = try await rig.history.day(day2)
        #expect(read.origin == .hub)
        #expect(read.value.points.map(\.timestamp) == points.map(\.timestamp))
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

    /// H4: every managed upload moves the hub's revision on. A read crossing one is served at the newer
    /// revision of the same recovery and is the hub's answer, not a hold.
    @Test func aManagedReadCrossingAnUploadIsServedNotHeld() async throws {
        let rig = try Rig()
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await rig.hub.setDays([.init(nil, [summary(day1)], "next", "a"), .init("next", [summary(day2)], nil, "b")])
        await rig.hub.landAnUploadOnEveryFirstPage()
        let read = try await rig.history.days(from: day1, to: day10)
        #expect(read.value.map(\.date) == [day1, day2])
        #expect(read.origin == .hub)
    }

    /// H4: a cursor continuation bound to an older revision is refused by the hub (409). Paging restarts from
    /// the first page and the read is served; it is never reported as a recovery hold.
    @Test func aCursorContinuationRefusedAfterAnUploadRestartsPagingSilently() async throws {
        let rig = try Rig()
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await rig.hub.setDays([.init(nil, [summary(day1)], "next", "a"), .init("next", [summary(day2)], nil, "b")])
        await rig.hub.refuseContinuation("next", times: 2)
        let read = try await rig.history.days(from: day1, to: day10)
        #expect(read.value.map(\.date) == [day1, day2])
        #expect(await rig.hub.requests.map(\.cursor) == [nil, "next", nil, "next", nil, "next"])
    }

    /// R2: another phone deletes history after the reply was served but before the closing status check. The revision
    /// advance may be that deletion, so the stale reply is not published as fresh; the read goes again.
    @Test func aDeletionLandingAfterTheReplyIsReadAgainNotPublishedStale() async throws {
        let rig = try Rig()
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "a")])
        await rig.hub.landADeletion(beforeStatusCheck: 1, leaving: [.init(nil, [summary(day2)], nil, "b")])
        let read = try await rig.history.days(from: day1, to: day10)
        #expect(read.value.map(\.date) == [day2])
        #expect(read.origin == .hub)
        #expect(await rig.hub.requests.count == 2)
    }
}

/// Keeps the error kinds of the events that say managed history was withheld.
private final class HeldLog: DiagnosticsLog {
    private let recorded = Mutex<[String]>([])
    var kinds: [String] { recorded.withLock { $0 } }

    func record(_ event: DiagnosticsEvent) {
        guard event.fields["event"] == .string("history_held"), case let .string(kind)? = event.fields["error"] else { return }
        recorded.withLock { $0.append(kind) }
    }
}
