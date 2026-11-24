import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// A sink whose `ackedSeq` read signals that it started and then waits until the test opens the gate.
private final class GatedAckSink: PointSink {
    private struct Gate {
        var open = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let acked: Int
    private let gate: Mutex<Gate>
    /// Yields once each time an `ackedSeq` read starts.
    let entered: AsyncStream<Void>
    private let enteredInput: AsyncStream<Void>.Continuation

    init(acked: Int, open: Bool = false) {
        self.acked = acked
        gate = Mutex(Gate(open: open))
        (entered, enteredInput) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .unbounded)
    }

    func openGate() {
        let waiter = gate.withLock { g -> CheckedContinuation<Void, Never>? in
            g.open = true
            defer { g.waiter = nil }
            return g.waiter
        }
        waiter?.resume()
    }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        throw ScriptedFailure()
    }

    func ackedSeq(installID: UUID) async throws -> Int {
        enteredInput.yield()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = gate.withLock { g -> Bool in
                if g.open { return true }
                g.waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return acked
    }
}

/// Every context the publisher sent, in order.
private final class SentContexts: Sendable {
    private let contexts = Mutex<[PhoneContext]>([])
    func record(_ context: PhoneContext) { contexts.withLock { $0.append(context) } }
    var last: PhoneContext? { contexts.withLock { $0.last } }
}

private func circle(_ lat: Double, _ lon: Double) -> ZoneCircle {
    ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: 100)
}

private let install = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!

/// Issue #46: a launch zone snapshot older than a published zone update must not restore a removed zone.
@Suite struct LaunchZoneRaceTests {
    @Test func aZoneRemovalPublishedDuringTheLaunchAckReadSurvivesLaunchAndHeartbeat() async throws {
        let home = circle(50, 10), work = circle(51, 11)
        let installs = MemoryInstallStore()
        installs.save(install)
        let sink = GatedAckSink(acked: 7)
        let sent = SentContexts()
        let publisher = PhoneContextPublisher(send: { sent.record($0) })
        let receiver = PhoneWatchReceiver(sink: sink, publisher: publisher, installs: installs)

        // The launch snapshot still holds both zones; the launch pauses in the acknowledgement read.
        let launch = Task { try await receiver.launch(zones: [home, work]) }
        for await _ in sink.entered { break }

        // The zone observation publishes the removal while the launch is paused.
        try await publisher.setZones([home])
        sink.openGate()

        let launched = try await launch.value
        #expect(launched.zones == [home])
        #expect(launched.ack == WatchAck(installID: install, ackedSeq: 7))
        #expect(sent.last?.zones == [home])

        let heartbeat = try await publisher.publish()
        #expect(heartbeat.zones == [home])
        #expect(heartbeat.ack == WatchAck(installID: install, ackedSeq: 7))
        #expect(sent.last?.zones == [home])
    }

    @Test func aSnapshotReadBeforeAZoneUpdateIsDroppedButTheAckIsTaken() async throws {
        let home = circle(50, 10), work = circle(51, 11)
        let installs = MemoryInstallStore()
        installs.save(install)
        let sink = GatedAckSink(acked: 3, open: true)
        let sent = SentContexts()
        let publisher = PhoneContextPublisher(send: { sent.record($0) })
        let receiver = PhoneWatchReceiver(sink: sink, publisher: publisher, installs: installs)

        // As in `WatchRuntime.start`: the generation is read before the stored zones, then an edit publishes.
        let asOf = await publisher.zonesGeneration
        try await publisher.setZones([home])
        let launched = try await receiver.launch(zones: [home, work], zonesAsOf: asOf)
        #expect(launched.zones == [home])
        #expect(launched.ack == WatchAck(installID: install, ackedSeq: 3))
    }

    @Test func theInitialLaunchCarriesTheRestoredZonesAndTheStoredAck() async throws {
        let home = circle(50, 10), work = circle(51, 11)
        let installs = MemoryInstallStore()
        installs.save(install)
        let sink = GatedAckSink(acked: 5, open: true)
        let sent = SentContexts()
        let publisher = PhoneContextPublisher(send: { sent.record($0) })
        let receiver = PhoneWatchReceiver(sink: sink, publisher: publisher, installs: installs)

        let asOf = await publisher.zonesGeneration
        let launched = try await receiver.launch(zones: [home, work], zonesAsOf: asOf)
        #expect(launched.zones == [home, work])
        #expect(launched.ack == WatchAck(installID: install, ackedSeq: 5))
        #expect(sent.last == launched)
        #expect(try await publisher.publish().zones == [home, work])
    }
}
