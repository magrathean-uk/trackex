import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Build 14 pilot: at home the zone monitor reported five exits in 12 s, each reopening a stream. An exit
/// now needs the monitor to report outside for the dwell, or a fix outside by its accuracy plus the
/// margin; a re-entry inside the dwell cancels it and opens nothing.
@MainActor
@Suite struct ZoneExitHysteresisTests {
    private let zones = [Fix.zone(north: 300, radius: 100)]

    private func startWait(_ monitor: ZoneExitMonitor) -> (Task<Void, any Error>, Flag) {
        let returned = Flag()
        let zones = zones
        let task = Task {
            try await monitor.waitUntilOutside(zones)
            returned.set()
        }
        return (task, returned)
    }

    @Test func flappingAtTheEdgeNeverEndsTheWait() async {
        let backend = FakeZoneMonitorBackend()
        let dwell = DwellGate()
        let requests = TentativeExitCounter()
        let monitor = ZoneExitMonitor(
            backend: backend, dwell: { try await dwell.wait() }, onTentativeExit: { requests.increment() })
        let (task, returned) = startWait(monitor)
        await settle("registered") { await backend.added == ["sleep1-zone0"] }
        for flap in 1...5 {
            await backend.send("sleep1-zone0", .unsatisfied)
            await settle("dwell \(flap) started") { dwell.held == 1 }
            await backend.send("sleep1-zone0", .satisfied)
            await settle("dwell \(flap) cancelled") { dwell.held == 0 }
        }
        dwell.releaseAll()
        await drainTasks()
        #expect(!returned.isSet, "no flap became an exit")
        #expect(dwell.started == 5)
        #expect(requests.value == 5, "each tentative exit asked for one fix")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aRealExitEndsTheWaitOnceTheDwellPasses() async throws {
        let backend = FakeZoneMonitorBackend()
        let dwell = DwellGate()
        let monitor = ZoneExitMonitor(backend: backend, dwell: { try await dwell.wait() })
        let (task, returned) = startWait(monitor)
        await settle("registered") { await backend.added == ["sleep1-zone0"] }
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("dwell started") { dwell.held == 1 }
        await drainTasks()
        #expect(!returned.isSet, "not before the dwell")
        dwell.releaseAll()
        try await task.value
        #expect(returned.isSet)
        await monitor.settled()
        #expect(await backend.live.isEmpty)
    }

    @Test func aFixInsideCancelsTheExitAndASteadyOutsideMonitorDoesNotRestartIt() async throws {
        let backend = FakeZoneMonitorBackend()
        let dwell = DwellGate()
        let monitor = ZoneExitMonitor(backend: backend, dwell: { try await dwell.wait() })
        let (task, returned) = startWait(monitor)
        await settle("registered") { await backend.added == ["sleep1-zone0"] }
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("dwell started") { dwell.held == 1 }
        await monitor.noteFixInside()
        await settle("dwell cancelled") { dwell.held == 0 }
        // The monitor repeats its outside estimate: the vetoed exit stays cancelled.
        let handled = await monitor.eventsHandled
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("the repeated estimate handled") { await monitor.eventsHandled == handled + 1 }
        await drainTasks()
        #expect(dwell.held == 0)
        #expect(dwell.started == 1)
        #expect(!returned.isSet)
        // A fresh transition is a new tentative exit, which the dwell confirms.
        await backend.send("sleep1-zone0", .satisfied)
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("second dwell started") { dwell.held == 1 }
        dwell.releaseAll()
        try await task.value
        #expect(returned.isSet)
        #expect(dwell.started == 2, "one dwell for each tentative exit, none for the vetoed estimate")
    }

    @Test func aCoarseOrOldFixOrADepartureInsideDoesNotCancelARealExit() async throws {
        let backend = FakeZoneMonitorBackend()
        let dwell = DwellGate()
        let monitor = ZoneExitMonitor(backend: backend, dwell: { try await dwell.wait() })
        let (task, returned) = startWait(monitor)
        await settle("registered") { await backend.added == ["sleep1-zone0"] }
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("dwell started") { dwell.held == 1 }
        let now = Fix.time(100)
        let weak: [LocationEvent] = [
            Fix.event(at: 100, north: 300, accuracy: 150), Fix.event(at: 60, north: 300),
            .visit(.left, Fix.sample(at: 100, north: 300))
        ]
        for event in weak { await monitor.noteFallback(event, in: zones, now: now) }
        await drainTasks()
        #expect(dwell.held == 1, "the exit is still being confirmed")
        dwell.releaseAll()
        try await task.value
        #expect(returned.isSet)
        #expect(ZoneExitHysteresis.cancelsExit(Fix.event(at: 95, north: 300), from: zones, now: now))
        #expect(ZoneExitHysteresis.cancelsExit(.visit(.arrived, Fix.sample(at: 100, north: 300)), from: zones, now: now))
    }

    @Test func aFixMustClearTheRimByItsAccuracyAndTheMargin() {
        let margin = ZoneExitHysteresis.marginMetres
        // The zone covers 200 m to 400 m north; a fix south of 200 m is outside.
        let justOutside = Fix.sample(at: 0, north: 200 - 10 - margin + 1, accuracy: 10)
        let clear = Fix.sample(at: 0, north: 200 - 10 - margin - 1, accuracy: 10)
        #expect(!ZoneExitHysteresis.confirmsExit(justOutside, from: zones))
        #expect(ZoneExitHysteresis.confirmsExit(clear, from: zones))
        #expect(!ZoneExitHysteresis.confirmsExit(Fix.sample(at: 0, north: 0, accuracy: -1), from: zones))
    }

    /// The engine's stand-in for the fallback applies the same rule while asleep: a fix outside the rim
    /// but within the margin wakes nothing and stores nothing.
    @Test func anUnheardFixWithinTheMarginLeavesTheSleepAndStoresNothing() async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.engine.start(launch: .user)
        await settle("sleep") { rig.engine.isZoneSleeping }
        await drainTasks()
        let stored = rig.sink.points.count
        rig.engine.recover(unheard: UnheardLocationEvent(sample: Fix.sample(at: 20, north: 185), epoch: source.epoch))
        await drainTasks()
        #expect(rig.engine.isZoneSleeping)
        #expect(source.updatesCount == 1, "no stream opened")
        #expect(rig.sink.points.count == stored)
        rig.engine.recover(unheard: UnheardLocationEvent(sample: Fix.sample(at: 30, north: 150), epoch: source.epoch))
        #expect(!rig.engine.isZoneSleeping, "a fix clear of the margin wakes the sleep")
        await settle("stream reopened") { source.updatesCount == 2 }
        rig.engine.stop()
    }
}

/// A dwell the test ends: every `wait` parks until `releaseAll`, or throws when its task is cancelled.
final class DwellGate: Sendable {
    private struct State {
        var next = 0
        var held: [Int: CheckedContinuation<Void, any Error>] = [:]
        var cancelled: Set<Int> = []
        var started = 0
    }

    private let state = Mutex(State())

    var held: Int { state.withLock { $0.held.count } }
    var started: Int { state.withLock { $0.started } }

    func wait() async throws {
        let id = state.withLock { state -> Int in
            state.next += 1
            state.started += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = state.withLock { state -> Bool in
                    if state.cancelled.contains(id) { return true }
                    state.held[id] = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                state.cancelled.insert(id)
                return state.held.removeValue(forKey: id)
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func releaseAll() {
        let all = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            defer { state.held = [:] }
            return Array(state.held.values)
        }
        for continuation in all { continuation.resume() }
    }
}

final class TentativeExitCounter: Sendable {
    private let state = Mutex(0)
    var value: Int { state.withLock { $0 } }
    func increment() { state.withLock { $0 += 1 } }
}
