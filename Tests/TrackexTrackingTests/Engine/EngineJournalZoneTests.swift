import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Review round 2 of #143: no fix inside a zone reaches the saved journal or stay, also after a zone is saved later.
@MainActor
@Suite struct EngineJournalZoneTests {
    let home = Fix.zone(north: 1000, radius: 100)

    private func inside(_ snapshot: EngineSnapshot?, _ circles: [ZoneCircle]) -> Bool {
        let set = ZoneSet(circles: circles)
        let points = (snapshot?.pending ?? []).flatMap(\.points)
        let stay = snapshot?.stay.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
        return points.contains { set.contains($0) } || stay.map { set.contains($0) } == true
    }

    @Test func aVisitInsideAZoneOpensNoStayAndSavesNothing() async throws {
        let state = MemoryEngineState()
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), .visit(.arrived, Fix.sample(at: 10, north: 1025))
        ], holdsOpen: true), zones: [home], state: state)
        rig.sink.failures.withLock { $0 = .max }
        rig.engine.start(launch: .user)
        await rig.settle { rig.diagnostics.events(.wake).contains { $0.fields["trigger"] == .string("visit") } }
        #expect(rig.diagnostics.events(.wake).contains { $0.fields["trigger"] == .string("visit") }, "the visit was handled")
        #expect(rig.engine.stay == nil)
        #expect(!inside(try stored(state), [home]))
        rig.engine.stop()
    }

    @Test(arguments: [false, true])
    func savingAZoneScrubsThePendingPointsAndTheStay(stopped: Bool) async throws {
        let state = MemoryEngineState()
        let zones = LiveZones()
        let source = ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), .stationary(true)
        ], holdsOpen: true)
        let sink = RecordingPointSink()
        sink.failures.withLock { $0 = .max }
        let engine = PhoneTrackingEngine(
            source: source, sink: sink, zones: zones, diagnostics: RecordingDiagnostics(), state: state,
            bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .user)
        for _ in 0..<10_000 where engine.stay == nil { await Task.yield() }
        let before = try stored(state)
        let pendingBefore = (before?.pending ?? []).flatMap(\.points)
        #expect(before?.stay != nil && pendingBefore.count >= 2)
        if stopped { engine.stop() }

        let covering = Fix.zone(north: 40, radius: 30)
        zones.set([covering])
        for _ in 0..<10_000 where inside(try stored(state), [covering]) { await Task.yield() }
        let after = try stored(state)
        #expect(!inside(after, [covering]))
        let kept = (after?.pending ?? []).flatMap(\.points)
        #expect(kept.contains { $0.timestamp == Fix.time(0) }, "the outside fix stays")
        if !stopped { engine.stop() }
    }

    /// #255: the store ends the observation in the middle of a recording. The one that replaces it gives its list
    /// to the recording too, so a zone saved meanwhile is slept in, and an owed break stays owed until a point
    /// carries it.
    @Test func aRecordingFollowsTheReopenedObservation() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], []], holdsOpen: true)
        let rig = OwnershipRig(source)
        rig.engine.zoneObservationPause = .milliseconds(5)
        rig.engine.start(launch: .user)
        await settle("first fix") { rig.sink.points.count == 1 && rig.engine.snapshot != nil }
        rig.engine.breakOwed = true
        let subscriptions = rig.zones.subscriptions

        rig.zones.endAll()
        await settle("observed again") { rig.zones.subscriptions > subscriptions }
        rig.zones.publish([Zones.a])
        await settle("the recording has the latest list") { rig.engine.snapshot == [Zones.a] }
        #expect(rig.engine.writeZones.contains(TrackingPipeline.point(from: Fix.sample(at: 0, north: 250))))
        #expect(rig.engine.breakOwed)

        source.push(Fix.event(at: 10, north: 250))
        await settle("asleep in the new zone") { rig.engine.isZoneSleeping }
        #expect(rig.sink.points.first { $0.timestamp == Fix.time(10) }?.breakBefore == true)
        #expect(rig.zones.subscriptions == subscriptions + 1, "one observation at a time")
        rig.engine.stop()
    }
}

func stored(_ state: MemoryEngineState) throws -> EngineSnapshot? { state.stored }

/// A zone store whose list the test changes; every subscription sees each change.
final class LiveZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Zone] = []
    private var feeds: [AsyncStream<[Zone]>.Continuation] = []

    func set(_ circles: [ZoneCircle]) {
        let zones = circles.map { Zone(id: UUID(), name: "zone", circle: $0) }
        let current = lock.withLock {
            list = zones
            return feeds
        }
        for feed in current { feed.yield(zones) }
    }

    func zones() async throws -> [Zone] { lock.withLock { list } }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Zone].self)
        lock.withLock {
            feeds.append(continuation)
            continuation.yield(list)
        }
        return stream
    }
}
