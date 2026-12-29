import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

@MainActor
@Suite("Map model refresh during the first load")
struct MapModelRefreshTests {
    private let dates = ["2025-06-01", "2026-03-04", "2026-11-12", "2026-11-13"]

    @Test("An upload that lands during the very first load queues one more read")
    func uploadDuringFirstLoadQueuesRefresh() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)

        await history.holdNextTracks()
        let first = Task { await model.load() }
        #expect(await history.waitUntilHolding(), "the first fetch was held")
        #expect(model.phase == .loading)
        await history.setDays(MapFixture.days(dates + ["2026-11-14"]), level: 3)
        await model.reloadIfStale(maxAge: 0)
        // A plain foreground check during the first load adds nothing.
        await model.reloadIfStale()
        #expect(await history.trackCalls.count == 1)

        await history.release()
        await first.value
        #expect(await history.trackCalls.count == 2)
        #expect(model.allDays.map(\.date.description).contains("2026-11-14"))
    }

    @Test("Upload ticks within a minute make one refresh; an import run's end, a reload and a period change are immediate")
    func backgroundRefreshesAreCoalesced() async {
        let clock = MapTestClock()
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now })
        await model.load()
        #expect(await history.trackCalls.count == 1)

        for _ in 0..<10 {
            clock.advance(5)
            await model.refreshAfterUpload()
        }
        #expect(await history.trackCalls.count == 2)

        clock.advance(61)
        await model.refreshAfterUpload()
        #expect(await history.trackCalls.count == 3)

        clock.advance(1)
        await model.refreshAfterImport()
        #expect(await history.trackCalls.count == 4)

        clock.advance(1)
        await model.refreshAfterUpload()
        #expect(await history.trackCalls.count == 4)

        await model.reload()
        #expect(await history.trackCalls.count == 5)
    }

    /// What the map's screen does with the upload status: it reads again when `MapUploadChange` differs.
    @Test("One upload is one refresh, an acknowledged deletion is one of its own, and the rest of the status none")
    func oneRefreshPerChangeOfTheUploadStatus() async {
        let clock = MapTestClock()
        let gate = SleepGate()
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now }, sleep: { try await gate.wait($0) })
        await model.load()
        var shown = OutboxStatus(pendingPoints: 40, queuedOperations: 1)
        func status(_ change: (inout OutboxStatus) -> Void) async {
            let previous = shown
            change(&shown)
            let (before, after) = (MapUploadChange(previous), MapUploadChange(shown))
            if after != before { await model.refresh(after: before, to: after) }
        }

        // The hub took the batch: the waiting points and the upload time move in one status.
        await status { ($0.pendingPoints, $0.lastUploadAt) = (0, clock.now) }
        #expect(await history.trackCalls.count == 2)
        #expect(await gate.requested.isEmpty, "no second refresh waits for the end of the minute")
        await status { ($0.queuedOperations, $0.quarantinedOperations, $0.quarantinedPoints) = (0, 1, 5) }
        #expect(await history.trackCalls.count == 2)

        clock.advance(61)
        await status { $0.pendingDeletions = 1 }
        #expect(await history.trackCalls.count == 2, "still waiting for the hub")
        await status { ($0.pendingDeletions, $0.lastDeletionAcknowledgedAt) = (0, clock.now) }
        #expect(await history.trackCalls.count == 3, "a deletion alone brings the history back")

        // An upload just before the confirmation has used the minute: the hidden routes do not wait for its end.
        clock.advance(61)
        await status { ($0.pendingDeletions, $0.lastUploadAt) = (1, clock.now) }
        #expect(await history.trackCalls.count == 4)
        clock.advance(2)
        await status { ($0.pendingDeletions, $0.lastDeletionAcknowledgedAt) = (0, clock.now) }
        #expect(await history.trackCalls.count == 5)
        #expect(await gate.requested.isEmpty)
    }

    @Test("The saved copy's caption follows why it is showing")
    func staleCauseFollowsTheReply() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)
        await history.setOrigin(.cache)
        await history.setCacheCause(.slow)
        await model.load()
        #expect(model.staleCause == .slow)
        #expect(model.staleCause?.mapCaption == "Showing saved map while the hub catches up")
        await history.setCacheCause(.unreachable)
        await model.reload()
        #expect(model.staleCause == .unreachable)
        await history.setOrigin(.hub)
        await model.reload()
        #expect(model.staleCause == nil)
    }

    @Test("An acknowledgement inside the window gets one trailing refresh at its end, however many arrive")
    func suppressedAcknowledgementsGetATrailingRefresh() async throws {
        let clock = MapTestClock()
        let gate = SleepGate()
        defer { gate.open() }
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now }, sleep: { try await gate.wait($0) })
        await model.load()
        await model.refreshAfterUpload()
        #expect(await history.trackCalls.count == 2)

        // The last acknowledgements land inside the minute: nothing yet, one refresh scheduled.
        clock.advance(10)
        await history.setDays(MapFixture.days(dates + ["2026-11-14"]), level: 3)
        await model.refreshAfterUpload()
        clock.advance(10)
        await model.refreshAfterUpload()
        #expect(await history.trackCalls.count == 2)
        try await requireEvent("the trailing refresh was scheduled") { !gate.requested.isEmpty }
        #expect(gate.requested == [.seconds(50)])

        clock.advance(40)
        gate.open()
        // Wait for the trailing refresh to be applied, not only requested.
        for _ in 0..<1000 where !model.allDays.map(\.date.description).contains("2026-11-14") { await Task.yield() }
        #expect(model.allDays.map(\.date.description).contains("2026-11-14"))
        #expect(await history.trackCalls.count == 3)
    }

    @Test("An import run's end cancels the pending trailing refresh, which it makes redundant")
    func importEndCancelsTheTrailingRefresh() async throws {
        let clock = MapTestClock()
        let gate = SleepGate()
        defer { gate.open() }
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now }, sleep: { try await gate.wait($0) })
        await model.load()
        await model.refreshAfterUpload()
        clock.advance(5)
        await model.refreshAfterUpload()
        try await requireEvent("the trailing refresh was scheduled") { !gate.requested.isEmpty }
        await model.refreshAfterImport()
        gate.open()
        for _ in 0..<20 { await Task.yield() }
        #expect(await history.trackCalls.count == 3)
    }
}

/// Parks every `sleep` the model asks for until `open()`; the trailing refresh task then wakes. Once open it stays
/// open, so a sleep that comes late, after a test gave up, does not park.
private final class SleepGate: Sendable {
    private struct State {
        var requested: [Duration] = []
        var waiters: [CheckedContinuation<Void, any Error>] = []
        var isOpen = false
    }

    private let state = Mutex(State())
    var requested: [Duration] { state.withLock { $0.requested } }

    func wait(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let parked = state.withLock { state in
                    state.requested.append(duration)
                    guard !state.isOpen, !Task.isCancelled else { return false }
                    state.waiters.append(continuation)
                    return true
                }
                // Outside the lock; a cancelled sleep throws, as `Task.sleep` does.
                if !parked { continuation.resume(with: Result { try Task.checkCancellation() }) }
            }
        } onCancel: {
            takeWaiters().forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    func open() {
        state.withLock { $0.isOpen = true }
        takeWaiters().forEach { $0.resume() }
    }

    private func takeWaiters() -> [CheckedContinuation<Void, any Error>] {
        state.withLock { state in
            defer { state.waiters = [] }
            return state.waiters
        }
    }
}
