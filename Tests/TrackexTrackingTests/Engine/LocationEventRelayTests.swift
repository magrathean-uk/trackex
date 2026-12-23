import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// The relay behind the iOS location source: who hears a significant change or a visit, and what a closed or full
/// stream does with one.
@MainActor
@Suite struct LocationEventRelayTests {
    private let zones = [Fix.zone(north: 300, radius: 100)]

    private func stream(_ capacity: Int = 8) -> (AsyncStream<LocationEvent>, CountingContinuation) {
        let (stream, raw) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(capacity))
        return (stream, CountingContinuation(raw))
    }

    private func collect(_ stream: AsyncStream<LocationEvent>) async -> [LocationEvent] {
        var events: [LocationEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    /// Unheard events in the order the relay reported them.
    private final class Unheard: Sendable {
        private let list = Mutex<[UnheardLocationEvent]>([])
        var events: [UnheardLocationEvent] { list.withLock { $0 } }
        func note(_ event: UnheardLocationEvent) { list.withLock { $0.append(event) } }
    }

    @Test func anEventGoesToEveryOpenSubscriptionOrToTheUnheardHandlerNeverToBoth() async {
        let relay = LocationEventRelay(), unheard = Unheard()
        relay.setUnheardHandler { unheard.note($0) }
        relay.broadcast(Fix.event(at: 0, north: 0))
        let (first, one) = stream(), (second, two) = stream()
        let a = relay.subscribe(one), b = relay.subscribe(two)
        #expect(a.epoch == 1)
        #expect(b.epoch == 2)
        relay.broadcast(Fix.event(at: 1, north: 0))
        relay.unsubscribe(a.id)
        relay.broadcast(Fix.event(at: 2, north: 0))
        relay.unsubscribe(b.id)
        relay.broadcast(.visit(.arrived, Fix.sample(at: 3, north: 0)))
        one.finish()
        two.finish()
        #expect(await collect(first) == [Fix.event(at: 1, north: 0)])
        #expect(await collect(second) == [Fix.event(at: 1, north: 0), Fix.event(at: 2, north: 0)])
        #expect(unheard.events == [
            UnheardLocationEvent(event: Fix.event(at: 0, north: 0), epoch: 0),
            UnheardLocationEvent(event: .visit(.arrived, Fix.sample(at: 3, north: 0)), epoch: 2)
        ], "each with the epoch it was observed at, a visit still a visit")
    }

    @Test func aFinishedSubscriptionAdmitsNothingMoreButKeepsWhatItHeld() async {
        let (events, continuation) = stream()
        continuation.yield(Fix.event(at: 0, north: 0))
        continuation.finish()
        continuation.yield(Fix.event(at: 1, north: 0))
        #expect(await collect(events) == [Fix.event(at: 0, north: 0)])
        #expect(continuation.dropped == 0, "refused after the seal, not dropped from a full buffer")
    }

    @Test func aFullBufferKeepsTheNewestEventsAndCountsTheRest() async {
        let (events, continuation) = stream(2)
        for second in 0..<5 { continuation.yield(Fix.event(at: TimeInterval(second), north: 0)) }
        #expect(continuation.dropped == 3)
        continuation.finish()
        #expect(await collect(events) == [3, 4].map { Fix.event(at: $0, north: 0) })
    }

    /// The engine says how many events a full buffer cost it.
    @Test func theEngineLogsWhatItsStreamDropped() async {
        let rig = EngineRig(ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)]], overflow: 7))
        _ = await rig.run()
        let line = rig.diagnostics.events(.session).first { $0.fields["state"] == .string("buffer_overflow") }
        #expect(line?.fields["dropped"] == .int(7))
    }

    /// The zone sleep's fallback is a subscription of its own: it hears what no stream does, returns on a fix clear of
    /// the zone and leaves nothing subscribed.
    @Test func theFallbackReturnsOnlyOnAFixClearOfTheZone() async throws {
        let relay = LocationEventRelay(), unheard = Unheard(), backend = FakeZoneMonitorBackend()
        relay.setUnheardHandler { unheard.note($0) }
        let monitor = ZoneExitMonitor(backend: backend, dwell: {})
        let returned = Flag(), zones = zones
        let wait = Task {
            try await relay.waitForFixOutside(zones, exits: monitor)
            returned.set()
        }
        // An event nobody hears yet goes to the handler; the first one that does not marks the subscription.
        await settle("subscribed") {
            let before = unheard.events.count
            relay.broadcast(.stationary(false))
            return unheard.events.count == before
        }
        relay.broadcast(Fix.event(at: 10, north: 300))
        relay.broadcast(Fix.event(at: 20, north: 190))
        await drainTasks()
        #expect(!returned.isSet, "inside, then outside but within the margin")
        relay.broadcast(Fix.event(at: 30, north: 0))
        try await wait.value
        #expect(returned.isSet)
        let before = unheard.events.count
        relay.broadcast(Fix.event(at: 40, north: 0))
        #expect(unheard.events.count == before + 1)
        #expect(unheard.events.last?.epoch == 1, "the fallback's subscription moved the epoch on")
    }

    @Test func aFixInsideHeardByTheFallbackCancelsATentativeExit() async throws {
        let relay = LocationEventRelay(), backend = FakeZoneMonitorBackend(), dwell = DwellGate()
        let monitor = ZoneExitMonitor(backend: backend, dwell: { try await dwell.wait() })
        let zones = zones
        let exit = Task { try await monitor.waitUntilOutside(zones) }
        await settle("registered") { await backend.added == ["sleep1-zone0"] }
        await backend.send("sleep1-zone0", .unsatisfied)
        await settle("tentative") { dwell.held == 1 }
        let fallback = Task { try await relay.waitForFixOutside(zones, exits: monitor) }
        var inside = Fix.sample(at: 0, north: 300)
        inside.timestamp = Date()
        await settle("cancelled by the fix inside") {
            relay.broadcast(.sample(inside))
            return dwell.held == 0
        }
        exit.cancel()
        fallback.cancel()
        await #expect(throws: CancellationError.self) { try await fallback.value }
        _ = try? await exit.value
    }
}
