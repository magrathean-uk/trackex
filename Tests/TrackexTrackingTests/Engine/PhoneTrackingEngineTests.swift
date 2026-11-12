import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

@MainActor
@Suite struct PhoneTrackingEngineTests {
    let diagnostics = RecordingDiagnostics()
    let collector = PointCollector()

    func run(_ events: [LocationEvent], launch: LaunchReason = .user) async -> (PhoneTrackingEngine, ScriptedLocationSource) {
        let source = ScriptedLocationSource(events)
        let collector = collector
        let engine = PhoneTrackingEngine(source: source, diagnostics: diagnostics, now: { Fix.start }, output: { collector.add($0) })
        engine.start(launch: launch)
        await engine.finished()
        return (engine, source)
    }

    @Test func emitsOnlyPointsThatPassSpacingEachWithSpeed() async {
        let script: [LocationEvent] = [
            Fix.event(at: 0, north: 0),
            Fix.event(at: 2, north: 30),                    // too soon
            Fix.event(at: 6, north: 10),                    // too close
            Fix.event(at: 8, north: 40),                    // kept
            Fix.event(at: 14, north: 80, accuracy: 60),     // accuracy worse than 50 m
            Fix.event(at: 15, north: 90, accuracy: -1),     // accuracy unknown
            Fix.event(at: 18, north: 70, speed: -1),        // kept, speed derived from the fix at 8 s
            Fix.event(at: 30, north: 120, speed: 4.5)       // kept
        ]
        _ = await run(script)
        let emitted = collector.all

        var spacing = PointSpacing()
        let expected = script.compactMap { event -> Point? in
            guard case .sample(let s) = event else { return nil }
            return TrackingPipeline.point(from: s)
        }.filter { spacing.accept($0) }
        #expect(emitted.map(\.timestamp) == expected.map(\.timestamp))
        #expect(emitted.map(\.timestamp) == [0, 8, 18, 30].map { Fix.start.addingTimeInterval($0) })
        #expect(emitted.allSatisfy { $0.speed >= 0 && $0.source == .phone })
        #expect(abs(emitted[2].speed - 3) < 1e-6, "30 m in 10 s from the previous usable fix")
        #expect(emitted[3].speed == 4.5)
    }

    @Test func emitsNothingWhileStationary() async {
        _ = await run([
            Fix.event(at: 0, north: 0),
            .stationary(true),
            Fix.event(at: 10, north: 40),
            Fix.event(at: 20, north: 80),
            .stationary(false),
            Fix.event(at: 30, north: 120)
        ])
        #expect(collector.all.map(\.timestamp) == [0, 30].map { Fix.start.addingTimeInterval($0) })
        #expect(diagnostics.states() == ["started", "paused", "resumed", "ended"])
        #expect(diagnostics.events(.wake).map(\.fields) == [["trigger": .string("motion")]])
    }

    @Test func aStationaryOnlyScriptEmitsNothing() async {
        _ = await run([.stationary(true), Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40)])
        #expect(collector.all.isEmpty)
    }

    @Test func unknownSpeedWithoutRecentReferenceIsNotEmitted() async {
        _ = await run([
            Fix.event(at: 0, north: 0, speed: -1),          // no reference at all
            Fix.event(at: 100, north: 200, speed: -1),      // reference 100 s old
            Fix.event(at: 110, north: 240, speed: -1)       // derived from the fix at 100 s
        ])
        #expect(collector.all.map(\.timestamp) == [Fix.start.addingTimeInterval(110)])
        #expect(abs((collector.all.first?.speed ?? 0) - 4) < 1e-6)
    }

    @Test(arguments: LaunchReason.allCases)
    func recordsLaunchWithReasonAndStartsSessionsSynchronously(reason: LaunchReason) {
        let source = ScriptedLocationSource([], holdsOpen: true)
        let engine = PhoneTrackingEngine(source: source, diagnostics: diagnostics, now: { Fix.start }, output: { _ in })
        engine.start(launch: reason)
        // Sessions and the update stream exist before `start` returns, i.e. inside didFinishLaunching.
        #expect(source.calls == [.authorization, .beginSessions, .updates])
        #expect(diagnostics.events(.launch).map(\.fields) == [[
            "reason": .string(reason.rawValue), "authorization": .string("always")
        ]])
        #expect(diagnostics.events(.session).first?.fields == [
            "state": .string("started"), "launch": .string(reason.rawValue), "tier_m": .int(10)
        ])
        engine.stop()
    }

    @Test func aSecondStartLogsTheLaunchWithoutNewSessions() {
        let source = ScriptedLocationSource([], holdsOpen: true)
        let engine = PhoneTrackingEngine(source: source, diagnostics: diagnostics) { _ in }
        engine.start(launch: .location)
        engine.start(launch: .user)
        #expect(source.calls == [.authorization, .beginSessions, .updates, .authorization])
        #expect(diagnostics.events(.launch).count == 2)
        engine.stop()
    }

    @Test func recordsWakes() async {
        let (engine, _) = await run([
            Fix.event(at: 0, north: 0),
            .visit(.arrived, Fix.sample(at: 60, north: 10)),
            Fix.event(at: 200, north: 400),
            Fix.event(at: 210, north: 440)
        ])
        engine.recordWake(.foreground)
        #expect(diagnostics.events(.wake).map(\.fields) == [
            ["trigger": .string("visit"), "event": .string("arrived")],
            ["trigger": .string("gap"), "gap_s": .int(200)],
            ["trigger": .string("foreground")]
        ])
        #expect(diagnostics.events(.wake)[1].time == Fix.start.addingTimeInterval(200))
    }

    @Test func recordsBlocksOnceAndTheRecovery() async {
        _ = await run([
            .blocked(.denied), .blocked(.denied), .blocked(.reducedAccuracy),
            Fix.event(at: 0, north: 0)
        ])
        #expect(diagnostics.states() == ["started", "blocked", "blocked", "running", "ended"])
        #expect(diagnostics.events(.session).compactMap { $0.fields["block"] } == [
            .string("denied"), .string("reduced_accuracy")
        ])
        #expect(collector.all.count == 1)
    }

    @Test func stopInvalidatesSessionsAndLogsTheCount() async {
        let source = ScriptedLocationSource([Fix.event(at: 0, north: 0)], holdsOpen: true)
        let collector = collector
        let engine = PhoneTrackingEngine(source: source, diagnostics: diagnostics) { collector.add($0) }
        engine.start(launch: .user)
        while collector.all.isEmpty { await Task.yield() }
        engine.stop()
        await engine.finished()
        #expect(!engine.isRunning)
        #expect(source.calls.last == .invalidate)
        #expect(diagnostics.events(.session).last?.fields == ["state": .string("stopped"), "points": .int(1)])
        engine.stop()
        #expect(diagnostics.states() == ["started", "stopped"], "a second stop logs nothing")
    }

    @Test func aStreamThatEndsReleasesTheSessions() async {
        let (engine, source) = await run([Fix.event(at: 0, north: 0)])
        #expect(!engine.isRunning)
        #expect(source.calls == [.authorization, .beginSessions, .updates, .invalidate])
        #expect(diagnostics.events(.session).last?.fields == ["state": .string("ended"), "points": .int(1)])
    }

    @Test func restartAfterStopKeepsTheNewRecording() async {
        let source = ScriptedLocationSource([], holdsOpen: true)
        let engine = PhoneTrackingEngine(source: source, diagnostics: diagnostics) { _ in }
        engine.start(launch: .user)
        engine.stop()
        engine.start(launch: .user)
        for _ in 0..<20 { await Task.yield() }
        #expect(engine.isRunning, "the first stream ending must not end the second recording")
        #expect(diagnostics.states() == ["started", "stopped", "started"])
        engine.stop()
    }
}
