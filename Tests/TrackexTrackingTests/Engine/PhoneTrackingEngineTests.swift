import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

@MainActor
@Suite struct PhoneTrackingEngineTests {
    @Test func emitsOnlyPointsThatPassSpacingEachWithSpeed() async throws {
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
        let emitted = await EngineRig(ScriptedLocationSource(script)).run()

        #expect(emitted.allSatisfy { $0.speed >= 0 && $0.source == .phone && $0.event == nil })
        // Written out, not taken from `PointSpacing`, and required before a point is read by its place.
        try #require(emitted.map(\.timestamp) == [0, 8, 18, 30].map(Fix.time))
        #expect(abs(emitted[2].speed - 3) < 1e-6, "30 m in 10 s from the previous usable fix")
        #expect(emitted[3].speed == 4.5)
    }

    @Test func allOutputGoesThroughThePointSinkAsThePhoneStream() async {
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), .stationary(true), Fix.event(at: 20, north: 41)
        ]))
        let points = await rig.run()
        #expect(points.map(\.event) == [nil, nil, .arrived])
        #expect(rig.sink.commits.allSatisfy { $0.origin == .phone })
        #expect(rig.sink.commits.map(\.endOfStream) == [false, false, true, true],
                "the arrived marker and the end of the stream release the held point")
        #expect(rig.sink.commits.last?.points.isEmpty == true)
        #expect(rig.engine.emittedCount == 3)
    }

    @Test func commitsThatFailUntilStopAreSentWithTheNextRecording() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], [Fix.event(at: 100, north: 500)]])
        let rig = EngineRig(source)
        rig.sink.failures.withLock { $0 = 2 }
        rig.engine.start(launch: .user)
        await rig.settle { rig.sink.failures.withLock { $0 } == 1 }
        rig.engine.stop()
        await rig.engine.finished()
        #expect(rig.sink.commits.isEmpty, "the fix and the stop's end of stream both failed")
        _ = await rig.run()
        #expect(rig.sink.commits.map(\.endOfStream) == [false, true, false, true], "the first recording's end still ends it")
        #expect(rig.sink.points.map(\.timestamp) == [0, 100].map(Fix.time))
    }

    @Test func aStationaryStartPlacesTheArrivedMarkerAtTheFirstUsableFix() async {
        let points = await EngineRig(ScriptedLocationSource([
            .stationary(true), Fix.event(at: 0, north: 0, accuracy: 80), Fix.event(at: 5, north: 3), Fix.event(at: 10, north: 40)
        ])).run()
        #expect(points.count == 1)
        #expect(points.first?.event == .arrived)
        #expect(points.first?.timestamp == Fix.time(5))
        #expect(points.first.map { abs($0.latitude - Fix.sample(at: 5, north: 3).latitude) < 1e-12 } == true)
    }

    @Test(arguments: LaunchReason.allCases)
    func recordsLaunchWithReasonAndStartsSessionsSynchronously(reason: LaunchReason) {
        let rig = EngineRig(ScriptedLocationSource([], holdsOpen: true))
        rig.engine.start(launch: reason)
        // Sessions and the update stream exist before `start` returns, i.e. inside didFinishLaunching.
        #expect(rig.source.calls == [.authorization, .beginSessions, .updates])
        #expect(rig.diagnostics.events(.launch).map(\.fields) == [[
            "reason": .string(reason.rawValue), "authorization": .string("always"),
            "cause": .string(reason == .user ? "user" : "reboot"), "after_reboot": .bool(reason != .user),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier))
        ]])
        #expect(rig.diagnostics.events(.session).first?.fields == [
            "state": .string("started"), "launch": .string(reason.rawValue)
        ])
        rig.engine.stop()
    }

    @Test func recordsWakes() async {
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0),
            .visit(.arrived, Fix.sample(at: 60, north: 10)),
            Fix.event(at: 200, north: 400),
            Fix.event(at: 210, north: 440)
        ]))
        _ = await rig.run()
        rig.engine.recordWake(.foreground)
        #expect(rig.diagnostics.events(.wake).map(\.fields) == [
            ["trigger": .string("visit"), "event": .string("arrived")],
            ["trigger": .string("gap"), "gap_s": .int(200)],
            ["trigger": .string("foreground")]
        ])
        #expect(rig.diagnostics.events(.wake)[1].time == Fix.time(200))
        #expect(rig.sink.points.map(\.event) == [nil, .arrived, .left, nil, nil])
    }

    @Test func recordsBlocksOnceAndTheRecovery() async {
        let rig = EngineRig(ScriptedLocationSource([
            .blocked(.denied), .blocked(.denied), .blocked(.reducedAccuracy),
            Fix.event(at: 0, north: 0)
        ]))
        let points = await rig.run()
        #expect(rig.diagnostics.states() == ["started", "blocked", "blocked", "running", "ended"])
        #expect(rig.diagnostics.events(.session).compactMap { $0.fields["block"] } == [
            .string("denied"), .string("reduced_accuracy")
        ])
        #expect(points.count == 1)
    }

    @Test func stopStopsTheStreamInvalidatesSessionsAndReleasesTheHeldPoint() async {
        let rig = EngineRig(ScriptedLocationSource([Fix.event(at: 0, north: 0)], holdsOpen: true))
        rig.engine.start(launch: .user)
        await rig.settle { !rig.sink.points.isEmpty }
        let fix = rig.sink.points
        #expect(fix.count == 1)
        #expect(rig.sink.stored.isEmpty, "the sink holds the last point until the stream is known to have ended")
        rig.engine.stop()
        await rig.engine.finished()
        #expect(rig.sink.stored == fix, "stopping released the held point into the sink's stored output")
        #expect(!rig.engine.isRunning)
        #expect(rig.source.calls.prefix(3) == [.authorization, .beginSessions, .updates])
        #expect(rig.source.calls.dropFirst(3).sorted { "\($0)" < "\($1)" } == [.invalidate, .updatesCancelled],
                "the stream stops (at once, or when the pump leaves its current commit) and the sessions end")
        #expect(rig.sink.commits.last == .init(points: [], origin: .phone, endOfStream: true))
        #expect(rig.diagnostics.events(.session).last?.fields == ["state": .string("stopped"), "points": .int(1)])
        rig.engine.stop()
        #expect(rig.diagnostics.states() == ["started", "stopped"], "a second stop logs nothing")
    }
}
