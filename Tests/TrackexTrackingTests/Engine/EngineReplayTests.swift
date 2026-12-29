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

    /// The phone settles 30 m along, then sets off again, all while the store opens; the engine starts ten minutes
    /// later. At 15 m/s, a first fix 90 m away needs 6 s, so the reported motion (100 s) dates the departure: dated by
    /// the time of handling, it would be 104 s. A first fix 370 m away needs longer than the motion allows, so the
    /// departure is earlier.
    @Test(arguments: zip([120.0, 400], [100, 110 - 370.0 / 15]))
    func aHeldPauseKeepsItsTimeAndTheHeldTripAfterItIsRecorded(firstFix: Double, departure: TimeInterval) async throws {
        let held: [HeldLocationEvent] = [
            HeldLocationEvent(Fix.event(at: 0, north: 0), receivedAt: Fix.time(0)),
            HeldLocationEvent(Fix.event(at: 10, north: 30), receivedAt: Fix.time(10)),
            HeldLocationEvent(.stationary(true), receivedAt: Fix.time(20)),
            HeldLocationEvent(.stationary(false), receivedAt: Fix.time(100)),
            HeldLocationEvent(Fix.event(at: 110, north: firstFix, speed: 15), receivedAt: Fix.time(110)),
            HeldLocationEvent(Fix.event(at: 120, north: firstFix + 150, speed: 15), receivedAt: Fix.time(120)),
            HeldLocationEvent(Fix.event(at: 130, north: firstFix + 300, speed: 15), receivedAt: Fix.time(130))
        ]
        let scripted = ScriptedLocationSource([Fix.event(at: 140, north: firstFix + 450, speed: 15)])
        let sink = RecordingPointSink()
        let engine = PhoneTrackingEngine(
            source: ReplayingSource(base: scripted, replay: held), sink: sink, zones: ScriptedZones(),
            diagnostics: RecordingDiagnostics(), state: MemoryEngineState(), bootTime: { Fix.bootTime },
            now: { Fix.time(600) })
        engine.start(launch: .location)
        await engine.finished()

        let points = sink.points
        try #require(points.map(\.event) == [nil, nil, .arrived, .left, nil, nil, nil, nil], "each once, held before live")
        #expect(points.allSatisfy { !$0.synthetic })
        let left = points[3].timestamp
        #expect(abs(left.timeIntervalSince(Fix.time(departure))) < 0.001, "the departure is dated by the reported motion")
        var others = points.map(\.timestamp)
        others.remove(at: 3)
        #expect(others == [0, 10, 20, 110, 120, 130, 140].map(Fix.time), "the pause is dated when it was reported")
    }
}
