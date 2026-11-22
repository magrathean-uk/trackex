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
        let monitor = ZoneExitMonitor(backend: backend)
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

        await backend.send("sleep1-zone0", .unsatisfied)
        await drainTasks()
        #expect(!currentReturned.isSet, "an old identifier cannot wake the current wait")
        await backend.send("sleep2-zone0", .unsatisfied)
        try? await current.value
        #expect(currentReturned.isSet)
        #expect(!oldReturned.isSet)
        await #expect(throws: CancellationError.self) { try await old.value }
    }

    @Test func aHeldRemovalOfTheOldWaitNeverTouchesTheNewConditions() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend)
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
        await backend.send("sleep1-zone0", .unsatisfied)
        await drainTasks()
        #expect(!currentReturned.isSet)
        await backend.send("sleep2-zone0", .unsatisfied)
        try? await current.value
        #expect(currentReturned.isSet)
        await monitor.settled()
        #expect(await backend.removed == ["sleep1-zone0", "sleep2-zone0"])
    }

    @Test func aCancellationDeliveredAfterTheNextWaitRegisteredRetiresOnlyItsOwnWait() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend)
        let (old, _) = startWait(monitor)
        await settle("old registered") { await backend.added == ["sleep1-zone0"] }
        let (current, currentReturned) = startWait(monitor)
        await settle("current registered") { await backend.added == ["sleep1-zone0", "sleep2-zone0"] }
        old.cancel()
        await #expect(throws: CancellationError.self) { try await old.value }
        await monitor.settled()
        #expect(await backend.removed == ["sleep1-zone0"])
        #expect(await backend.live == ["sleep2-zone0"])
        await backend.send("sleep1-zone0", .unsatisfied)
        await drainTasks()
        #expect(!currentReturned.isSet)
        await backend.send("sleep2-zone0", .unsatisfied)
        try? await current.value
        #expect(currentReturned.isSet)
        #expect(await backend.opens == 1, "one monitor and one event reader for the process")
    }

    @Test func aWaitReturnsWhenEveryOneOfItsZonesReportsUnsatisfied() async {
        let backend = FakeZoneMonitorBackend()
        let monitor = ZoneExitMonitor(backend: backend)
        let pair = [Fix.zone(north: 300, radius: 100), Fix.zone(north: 350, radius: 100)]
        let returned = Flag()
        let task = Task {
            try await monitor.waitUntilOutside(pair)
            returned.set()
        }
        await settle("registered") { await backend.added.count == 2 }
        await backend.send("sleep1-zone0", .unsatisfied)
        await backend.send("sleep1-zone1", .unknown)
        await drainTasks()
        #expect(!returned.isSet)
        await backend.send("sleep1-zone1", .unsatisfied)
        try? await task.value
        #expect(returned.isSet)
    }
}
