import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Events held before the engine existed (the app's launch held them while its store opened) are handled first,
/// in order, each at the time it arrived, so the engine sees the sequence it would have seen live.
@MainActor
@Suite struct EngineReplayTests {
    /// The scripted source, except that its first subscription carries `replay`.
    final class ReplayingSource: LocationSampleSource {
        let base: ScriptedLocationSource
        let replay: [HeldLocationEvent]
        private let first = Flag()

        init(base: ScriptedLocationSource, replay: [HeldLocationEvent]) {
            self.base = base
            self.replay = replay
        }

        func authorization() -> LocationAuthorization { base.authorization() }

        @MainActor
        func beginSessions() -> any LocationSessionHandle { base.beginSessions() }

        func updates() -> LocationSubscription {
            let live = base.updates()
            guard !first.isSet else { return live }
            first.set()
            return LocationSubscription(
                stream: live.stream, finishProducing: live.finishProducing, overflow: live.overflow, epoch: live.epoch,
                replay: replay)
        }

        func waitUntilOutside(_ zones: [ZoneCircle]) async throws { try await base.waitUntilOutside(zones) }
    }

    @Test func aHeldPauseKeepsItsTimeAndTheHeldTripAfterItIsRecorded() async {
        // The phone settles, then sets off again, all while the store opens; the engine starts ten minutes later.
        let held: [HeldLocationEvent] = [
            HeldLocationEvent(Fix.event(at: 0, north: 0), receivedAt: Fix.time(0)),
            HeldLocationEvent(Fix.event(at: 10, north: 30), receivedAt: Fix.time(10)),
            HeldLocationEvent(.stationary(true), receivedAt: Fix.time(20)),
            HeldLocationEvent(.stationary(false), receivedAt: Fix.time(100)),
            HeldLocationEvent(Fix.event(at: 110, north: 400, speed: 15), receivedAt: Fix.time(110)),
            HeldLocationEvent(Fix.event(at: 120, north: 550, speed: 15), receivedAt: Fix.time(120)),
            HeldLocationEvent(Fix.event(at: 130, north: 700, speed: 15), receivedAt: Fix.time(130))
        ]
        let scripted = ScriptedLocationSource([Fix.event(at: 140, north: 850, speed: 15)])
        let sink = RecordingPointSink()
        let engine = PhoneTrackingEngine(
            source: ReplayingSource(base: scripted, replay: held), sink: sink, zones: ScriptedZones(),
            diagnostics: RecordingDiagnostics(), state: MemoryEngineState(), bootTime: { Fix.bootTime },
            now: { Fix.time(600) })
        engine.start(launch: .location)
        await engine.finished()

        let points = sink.points
        let arrived = points.first { $0.event == .arrived }
        #expect(arrived?.timestamp == Fix.time(20), "the pause is dated when it was reported, not when it was handled")
        #expect(points.contains { $0.event == .left }, "the held trip closed the stay")
        let fixes = points.filter { $0.event == nil && !$0.synthetic }.map(\.timestamp)
        for second in [110.0, 120, 130, 140] {
            #expect(fixes.contains(Fix.time(second)), "the fix at \(second) s is recorded")
        }
        #expect(points.map(\.timestamp) == points.map(\.timestamp).sorted(), "held events come first, then live ones")
    }
}
