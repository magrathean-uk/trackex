import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Review fault: an old `CLMonitor` wait's cleanup cleared the new wait's conditions or waiter. The
/// ownership logic runs on a fake backend whose adds and removals can be held; the significant-change
/// fallback is not involved (deliberately silent).
@MainActor
@Suite struct ZoneExitMonitorTests {
    let zones = [Fix.zone(north: 300, radius: 100)]

    /// Starts a wait and returns its task plus a flag set when it returns normally.
    private func startWait(_ monitor: ZoneExitMonitor) -> (Task<Void, any Error>, Flag) {
        let returned = Flag()
        let zones = zones
        let task = Task {
            try await monitor.waitUntilOutside(zones)
            returned.set()
        }
        return (task, returned)
    }

    @Test func aLateAddOfARetiredWaitIsRemovedByItsOwnIdentifierAndOnlyTheCurrentExitWakes() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        await backend.gateAdds("sleep1-")
        let (old, oldReturned) = startWait(monitor)
        await settle("old add held") { await backend.heldAddCount == 1 }
        old.cancel()
        let (current, currentReturned) = startWait(monitor)
        await drainTasks()
        #expect(await backend.added.isEmpty, "the new add waits behind the old one")

        await backend.releaseAdds()
        await settle("current registered") { await backend.added.contains("sleep2-zone0") }
        await monitor.settled()
        #expect(await backend.removed == ["sleep1-zone0"], "the late add was removed by its own identifier")
        #expect(await backend.live == ["sleep2-zone0"])
        #expect(await monitor.activeWaits == 1)

        let handled = await monitor.eventsHandled
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("the retired event handled") { await monitor.eventsHandled == handled + 1 }
        #expect(!currentReturned.isSet, "an old identifier cannot wake the current wait")
        await backend.send("sleep2-zone0", .unsatisfied)
        try? await current.value
        #expect(currentReturned.isSet)
        #expect(!oldReturned.isSet)
        await #expect(throws: CancellationError.self) { try await old.value }
    }

    @Test func aHeldRemovalOfTheOldWaitNeverTouchesTheNewConditions() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let (old, _) = startWait(monitor)
        await settle("old registered") { await backend.added == ["sleep1-zone0"] }
        await backend.gateRemoves("sleep1-")
        old.cancel()
        await settle("old removal held") { await backend.heldRemoveCount == 1 }
        await #expect(throws: CancellationError.self) { try await old.value }

        let (current, currentReturned) = startWait(monitor)
        await drainTasks()
        #expect(await backend.added == ["sleep1-zone0"], "registration waits for the removal before it")
        await backend.releaseRemoves()
        await settle("current registered") { await backend.added.contains("sleep2-zone0") }
        #expect(await backend.removed == ["sleep1-zone0"])
        let handled = await monitor.eventsHandled
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("the retired event handled") { await monitor.eventsHandled == handled + 1 }
        #expect(!currentReturned.isSet)
        await backend.send("sleep2-zone0", .unsatisfied)
        try? await current.value
        #expect(currentReturned.isSet)
        await monitor.settled()
        #expect(await backend.removed == ["sleep1-zone0", "sleep2-zone0"])
    }

    @Test func aCancellationDeliveredAfterTheNextWaitRegisteredRetiresOnlyItsOwnWait() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let (old, _) = startWait(monitor)
        await settle("old registered") { await backend.added == ["sleep1-zone0"] }
        let (current, currentReturned) = startWait(monitor)
        await settle("current registered") { await backend.added == ["sleep1-zone0", "sleep2-zone0"] }
        old.cancel()
        await #expect(throws: CancellationError.self) { try await old.value }
        await monitor.settled()
        #expect(await backend.removed == ["sleep1-zone0"])
        #expect(await backend.live == ["sleep2-zone0"])
        let handled = await monitor.eventsHandled
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("the retired event handled") { await monitor.eventsHandled == handled + 1 }
        await drainTasks()
        #expect(!currentReturned.isSet)
        await backend.send("sleep2-zone0", .unsatisfied)
        try? await current.value
        #expect(currentReturned.isSet)
        #expect(await backend.opens == 1, "one monitor and one event reader for the process")
    }

    @Test func aWaitReturnsWhenEveryOneOfItsZonesReportsUnsatisfied() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let pair = [Fix.zone(north: 300, radius: 100), Fix.zone(north: 350, radius: 100)]
        let returned = Flag()
        let task = Task {
            try await monitor.waitUntilOutside(pair)
            returned.set()
        }
        await settle("registered") { await backend.added.count == 2 }
        let handled = await monitor.eventsHandled
        await backend.send("sleep1-zone0", .unsatisfied)
        await backend.send("sleep1-zone1", .unknown)
        await settle("both events handled") { await monitor.eventsHandled == handled + 2 }
        await drainTasks()
        #expect(!returned.isSet)
        await backend.send("sleep1-zone1", .unsatisfied)
        try? await task.value
        #expect(returned.isSet)
    }

    // MARK: Finding 7: the monitoring budget

    private let pair = [Fix.zone(north: 300, radius: 100), Fix.zone(north: 350, radius: 100)]

    /// A sleep whose conditions fill the budget is retired while its last add is in flight; the
    /// replacement's adds run only after the retired sleep's removals.
    @Test func aReplacementsAddsWaitForTheRetiredSleepsRemovals() async {
        let backend = FakeZoneMonitorBackend(limit: 2)
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let pair = pair
        await backend.gateAdds("sleep1-zone1")
        let old = Task { try await monitor.waitUntilOutside(pair) }
        await settle("old's last add in flight") { await backend.heldAddCount == 1 }
        old.cancel()
        let current = Task { try await monitor.waitUntilOutside(pair) }
        await drainTasks()
        await backend.releaseAdds()
        await settle("current registered") { await backend.live == ["sleep2-zone0", "sleep2-zone1"] }
        #expect(await backend.exceeded.isEmpty, "the budget was never exceeded")
        current.cancel()
        _ = try? await old.value
        _ = try? await current.value
    }

    @Test func aConditionTheBudgetRefusesFailsTheWaitAndRemovesItsConditions() async {
        let backend = FakeZoneMonitorBackend(limit: 1)
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let pair = pair
        let failed = Flag()
        let task = Task {
            do {
                try await monitor.waitUntilOutside(pair)
            } catch ZoneMonitorError.conditionLimitExceeded {
                failed.set()
            }
        }
        await settle("limit surfaced") { failed.isSet }
        await monitor.settled()
        #expect(await backend.live.isEmpty)
        task.cancel()
        _ = try? await task.value
    }
}

extension ZoneExitMonitorTests {
    /// The fallback fix wins at once, without waiting for the monitor's registration to finish.
    @Test func aFallbackFixWinsAtOnceWhileTheMonitorsRegistrationIsHeld() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        await backend.gateAdds("sleep1-")
        let (fix, sendFix) = AsyncStream.makeStream(of: Void.self)
        let returned = Flag()
        let zones = zones
        let race = Task {
            try await ZoneExitRace.firstExit(
                monitor: { try await monitor.waitUntilOutside(zones) },
                fallback: {
                    for await _ in fix { return }
                    throw CancellationError()
                })
            returned.set()
        }
        await settle("add held") { await backend.heldAddCount == 1 }
        sendFix.yield(())
        await settle("the fallback wins without waiting for the held add") { returned.isSet }
        await backend.releaseAdds()
        await monitor.settled()
        guard returned.isSet else {
            race.cancel()
            sendFix.finish()
            await backend.send("sleep1-zone0", .unsatisfied)
            return
        }
        #expect(await backend.live.isEmpty, "the late add is removed by its own identifier")
        _ = try? await race.value
    }

    // MARK: Fix round 2: a wait cancelled inside open()

    /// Sleep A's fallback wins while A's monitor still awaits `open()`, and sleep B's wait starts. When
    /// `open()` completes, cancelled A must not retire B. B runs at a higher priority than A, so the actor
    /// resumes B first: the order in which a wait that registers after `open()` retires the newer one.
    @Test func aCancelledWaitResumingFromOpenLeavesTheNewerWaitAlone() async {
        let backend = FakeZoneMonitorBackend()
        await backend.gateOpen()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let zones = zones
        let (fix, sendFix) = AsyncStream.makeStream(of: Void.self)
        let raceA = Task(priority: .background) {
            try await ZoneExitRace.firstExit(
                monitor: { try await monitor.waitUntilOutside(zones) },
                fallback: {
                    for await _ in fix { return }
                    throw CancellationError()
                })
        }
        await settle("A's monitor awaits open") { await backend.isOpenHeld }
        sendFix.yield(())
        try? await raceA.value

        let returned = Flag(), failed = Flag()
        let waitB = Task(priority: .high) {
            do {
                try await monitor.waitUntilOutside(zones)
                returned.set()
            } catch {
                failed.set()
            }
        }
        await drainTasks()
        await backend.releaseOpen()
        await settle("registered") { await !backend.added.isEmpty }
        await monitor.settled()
        await drainTasks()
        #expect(!failed.isSet, "B is not retired by the cancelled wait")
        #expect(await backend.live.count == 1)
        for id in await backend.live { await backend.send(id, .unsatisfied) }
        await settle("B returns on its own exit") { returned.isSet || failed.isSet }
        #expect(returned.isSet)
        _ = await waitB.value
    }

    // MARK: Fix round 3: a wait cancelled before it enters the actor

    /// Sleep A's monitor task is cancelled before it reaches the actor, while sleep B's wait awaits
    /// `open()`. A enters late: it takes no token, so B registers and returns only on its own exit.
    @Test func aWaitCancelledBeforeItEntersTakesNoToken() async {
        let backend = FakeZoneMonitorBackend()
        await backend.gateOpen()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let zones = zones
        let returned = Flag(), failed = Flag()
        let waitB = Task {
            do {
                try await monitor.waitUntilOutside(zones)
                returned.set()
            } catch {
                failed.set()
            }
        }
        await settle("B awaits open") { await backend.isOpenHeld }
        let lateA = Task {
            while !Task.isCancelled { await Task.yield() }
            try await monitor.waitUntilOutside(zones)
        }
        lateA.cancel()
        await drainTasks()
        await backend.releaseOpen()
        await #expect(throws: CancellationError.self) { try await lateA.value }
        await settle("registered") { await !backend.added.isEmpty }
        await monitor.settled()
        await drainTasks()
        #expect(!failed.isSet, "B is not superseded by the cancelled wait")
        #expect(await backend.added == ["sleep1-zone0"])
        for id in await backend.live { await backend.send(id, .unsatisfied) }
        await settle("B returns on its own exit") { returned.isSet || failed.isSet }
        #expect(returned.isSet)
        _ = await waitB.value
    }

    @Test func aMonitorWhoseEventsEndFailsTheWaitAndTheNextOneOpensItAgain() async throws {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let (first, _) = startWait(monitor)
        await settle("registered") { await backend.added == ["sleep1-zone0"] }
        await backend.events?.finish()
        await #expect(throws: ZoneMonitorError.monitorEnded) { try await first.value }

        let (second, returned) = startWait(monitor)
        await settle("registered again") { await backend.live == ["sleep2-zone0"] }
        #expect(await backend.opens == 2)
        await backend.send("sleep2-zone0", .unsatisfied)
        try await second.value
        #expect(returned.isSet, "the new monitor reports the exit")
    }

    @Test func aMonitorRefusedByTheBudgetLeavesTheFallbackToWake() async {
        let backend = FakeZoneMonitorBackend(limit: 0)
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let (fix, sendFix) = AsyncStream.makeStream(of: Void.self)
        let returned = Flag()
        let zones = zones
        let race = Task {
            try await ZoneExitRace.firstExit(
                monitor: { try await monitor.waitUntilOutside(zones) },
                fallback: {
                    for await _ in fix { return }
                    throw CancellationError()
                })
            returned.set()
        }
        await settle("refused") { await backend.exceeded == ["sleep1-zone0"] }
        await drainTasks()
        #expect(!returned.isSet, "a refused condition is not an exit")
        sendFix.yield(())
        try? await race.value
        #expect(returned.isSet, "the fallback fix still wakes")
    }
}
