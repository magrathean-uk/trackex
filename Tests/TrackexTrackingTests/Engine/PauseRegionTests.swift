import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Records the pause regions the engine sets; reports them plus one fixed 300 m watchdog circle.
@MainActor
final class FakePauseRegionMonitor: PauseRegionMonitoring {
    private(set) var circles: [ZoneCircle] = []
    private(set) var stops = 0
    func monitorPause(_ circle: ZoneCircle) { circles.append(circle) }
    func stopPause() { stops += 1 }
    func monitoredRegions() -> MonitoredRegions {
        MonitoredRegions(count: circles.isEmpty ? 1 : 2, leaveRadiiMetres: circles.isEmpty ? [300] : [300, 150])
    }
}

/// Commits like the app's sink: every stored phone point goes to the watchdog.
private struct WatchdogForwardingSink: PointSink {
    let watchdog: PhoneWatchdog
    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        if let last = points.last(where: { $0.source == .phone }) { await watchdog.didRecord(last) }
        return PointSinkReceipt(stored: points.count)
    }
    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}

/// n20: a paused, suspended or ended app is woken by a 150 m leave region around where it paused.
@MainActor
@Suite struct PauseRegionTests {
    private func field(_ event: DiagnosticsEvent?, _ name: String) -> DiagnosticsValue? { event?.fields[name] }

    private func pausedRig(_ monitor: FakePauseRegionMonitor) async -> EngineRig {
        // A usable fix, then a poor one that is still the latest fix, then the pause.
        let rig = EngineRig(ScriptedLocationSource(segments: [[
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), Fix.event(at: 20, north: 60, accuracy: 200),
            .stationary(true)
        ], [.stationary(false), Fix.event(at: 400, north: 400)]], holdsOpen: true), pauseRegion: monitor)
        rig.engine.start(launch: .user)
        await rig.settle { !monitor.circles.isEmpty }
        return rig
    }

    @Test func aPauseSetsA150MetreRegionAtTheLatestFix() async {
        let monitor = FakePauseRegionMonitor()
        let rig = await pausedRig(monitor)
        #expect(monitor.circles == [ZoneCircle(
            centre: Fix.sample(at: 10, north: 40).coordinate, radiusMetres: 150)], "the latest usable fix, recorded or not")
        let line = rig.diagnostics.events(.session).first { field($0, "state") == .string("pause_region") }
        #expect(field(line, "radius_m") == .double(150))
        #expect(field(line, "regions") == .int(2))
        #expect(field(line, "leave_radii_m") == .string("150,300"))
        #expect(line?.fields.keys.contains { $0.contains("lat") || $0.contains("lon") } == false)
        rig.engine.stop()
    }

    @Test func aPauseBeforeAnyFixSetsTheRegionAtTheFirstFix() async {
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource([.stationary(true), Fix.event(at: 5, north: 0)]), pauseRegion: monitor)
        _ = await rig.run()
        #expect(rig.diagnostics.states().contains("pause_region_skipped"))
        #expect(monitor.circles.map(\.centre) == [Fix.sample(at: 5, north: 0).coordinate])
    }

    /// The silent-tracking alert follows the engine: moving while streaming, quiet on a pause, moving again
    /// on the pause exit, quiet on the stop.
    @Test func activityFollowsPauseResumeAndStop() async {
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource(segments: [[
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), .stationary(true)
        ], [.stationary(false), Fix.event(at: 400, north: 400)]], holdsOpen: true), pauseRegion: monitor)
        var seen: [TrackingActivity] = []
        rig.engine.onActivity = { seen.append($0) }
        rig.engine.start(launch: .user)
        await rig.settle { !monitor.circles.isEmpty }
        rig.engine.pauseRegionDidExit(at: nil)
        await rig.settle { rig.sink.points.contains { $0.timestamp == Fix.time(400) } }
        rig.engine.stop()
        #expect(seen == [.moving, .quiet(.pause), .moving, .quiet(.stop)])
    }

    @Test func anExitWhilePausedResumesLiveUpdates() async {
        let monitor = FakePauseRegionMonitor()
        let rig = await pausedRig(monitor)
        #expect(rig.engine.isRunning)
        rig.engine.pauseRegionDidExit(at: nil)
        await rig.settle { rig.source.calls.filter { $0 == .updates }.count == 2 }
        #expect(rig.source.calls.contains(.updatesCancelled), "the paused stream was replaced")
        #expect(rig.source.calls.filter { $0 == .updates }.count == 2)
        #expect(rig.source.calls.filter { $0 == .beginSessions }.count == 1)
        #expect(rig.engine.isRunning)
        let wake = rig.diagnostics.events(.wake).first { field($0, "trigger") == .string("pause_exit") }
        #expect(field(wake, "action") == .string("resumed"))
        await rig.settle { rig.sink.points.contains { $0.timestamp == Fix.time(400) } }
        #expect(rig.sink.points.last?.timestamp == Fix.time(400), "the new stream records again")
        #expect(rig.diagnostics.states().filter { $0 == "ended" }.isEmpty)
        rig.engine.stop()
    }

    /// The stream gave up while paused: the exit's new recording counts as moving, so the silent alert is armed.
    @Test func anExitAfterAStreamEndedWhilePausedReportsMovement() async {
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource(segments: [[
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), .stationary(true)
        ], []], holdsOpen: true), pauseRegion: monitor)
        var seen: [TrackingActivity] = []
        rig.engine.onActivity = { seen.append($0) }
        rig.engine.start(launch: .user)
        await rig.settle { !monitor.circles.isEmpty }
        rig.source.endStream()
        await rig.settle { !rig.engine.isRunning }
        rig.engine.pauseRegionDidExit(at: nil)
        #expect(rig.engine.isRunning)
        #expect(seen == [.moving, .quiet(.pause), .moving])
        rig.engine.stop()
    }

    @Test func anExitAfterARelaunchStartsTracking() async {
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource([Fix.event(at: 0, north: 0)], holdsOpen: true), pauseRegion: monitor)
        #expect(!rig.engine.isRunning)
        rig.engine.pauseRegionDidExit(at: Fix.sample(at: 0, north: 200).coordinate)
        #expect(rig.engine.isRunning)
        #expect(rig.source.calls.prefix(3) == [.authorization, .beginSessions, .updates])
        let wake = rig.diagnostics.events(.wake).first { field($0, "trigger") == .string("pause_exit") }
        #expect(field(wake, "action") == .string("started"))
        let launch = rig.diagnostics.events(.launch).last
        #expect(field(launch, "reason") == .string("location"))
        #expect(field(launch, "pid") == .int(Int(ProcessInfo.processInfo.processIdentifier)))
        #expect(field(launch, "regions") == .int(1))
        #expect(field(launch, "leave_radii_m") == .string("300"))
        // A second exit while running and moving changes nothing.
        rig.engine.pauseRegionDidExit(at: nil)
        #expect(rig.diagnostics.events(.launch).count == 1)
        rig.engine.stop()
    }

    @Test func aRegionSetOnTheStationaryEventMovesOnceToTheNextFix() async {
        // Core Location reports the stationary flag before that update's own fix.
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), .stationary(true), Fix.event(at: 5, north: 500), Fix.event(at: 10, north: 505)
        ]), pauseRegion: monitor)
        _ = await rig.run()
        #expect(monitor.circles.map(\.centre) == [0, 500].map { Fix.sample(at: 0, north: $0).coordinate })
        let lines = rig.diagnostics.events(.session).filter { field($0, "state") == .string("pause_region") }
        #expect(lines.map { field($0, "recentred") } == [.bool(false), .bool(true)])
    }

    @Test func aDelayedSampleDoesNotConsumeThePauseRecentre() async {
        let monitor = FakePauseRegionMonitor()
        let recent = Fix.sample(at: 10, north: 0)
        let next = Fix.sample(at: 20, north: 500)
        let rig = EngineRig(ScriptedLocationSource([
            .sample(recent), .stationary(true), Fix.event(at: 5, north: 200), .sample(next)
        ]), pauseRegion: monitor)
        _ = await rig.run()
        #expect(monitor.circles.map(\.centre) == [recent.coordinate, next.coordinate])
    }

    @Test func aUsableFixFarFromANewerFixIsNotTheCentre() async {
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 30, north: 400, accuracy: 200), .stationary(true)
        ]), pauseRegion: monitor)
        _ = await rig.run()
        #expect(monitor.circles.map(\.centre) == [Fix.sample(at: 0, north: 400).coordinate])
    }

    @Test func anExitWhilePausedKeepsTheStayUntilTheExit() {
        var pipeline = TrackingPipeline()
        _ = pipeline.handle(Fix.event(at: 0, north: 0), now: Fix.time(0))
        _ = pipeline.handle(.stationary(true), now: Fix.time(10))
        #expect(pipeline.stay != nil)
        pipeline.resume(at: Fix.time(900))
        #expect(pipeline.stay?.movingSince == Fix.time(900))
        let step = pipeline.handle(Fix.event(at: 1000, north: 400, speed: 50), now: Fix.time(1000))
        #expect(step.points.map(\.event) == [.left, nil])
        #expect(step.points.first?.timestamp == Fix.time(900), "the stay lasts until the exit, not until its arrival")
    }

    @Test func stopPauseRegionStopsMonitoringIt() {
        let monitor = FakePauseRegionMonitor()
        let rig = EngineRig(ScriptedLocationSource([]), pauseRegion: monitor)
        rig.engine.stopPauseRegion()
        #expect(monitor.stops == 1)
    }

    @Test(arguments: [LaunchReason.location, .user])
    func theFirstExitInALocationLaunchIsMarkedRelaunched(reason: LaunchReason) {
        let rig = EngineRig(ScriptedLocationSource([], holdsOpen: true), pauseRegion: FakePauseRegionMonitor())
        rig.engine.start(launch: reason)
        rig.engine.pauseRegionDidExit(at: nil)
        rig.engine.pauseRegionDidExit(at: nil)
        let wakes = rig.diagnostics.events(.wake).filter { field($0, "trigger") == .string("pause_exit") }
        #expect(wakes.map { field($0, "action") } == [.string("running"), .string("running")])
        #expect(wakes.map { field($0, "relaunched") } == [.bool(reason == .location), .bool(false)])
        rig.engine.stop()
    }

    @Test func recordingWhileMovingStillRecentresTheWatchdogCircle() async {
        let monitor = FakePauseRegionMonitor(), circle = FakeWatchdogRegionMonitor()
        let dog = PhoneWatchdog(centre: FakeWatchdogCentre(), regionMonitor: circle)
        let source = ScriptedLocationSource([Fix.event(at: 0, north: 0), Fix.event(at: 60, north: 100), Fix.event(at: 120, north: 400)])
        let engine = PhoneTrackingEngine(
            source: source, sink: WatchdogForwardingSink(watchdog: dog), zones: ScriptedZones(),
            diagnostics: RecordingDiagnostics(), state: MemoryEngineState(), pauseRegion: monitor,
            bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .user)
        await engine.finished()
        #expect(circle.circles.map(\.centre) == [0, 100, 400].map { Fix.sample(at: 0, north: $0).coordinate })
        #expect(circle.circles.allSatisfy { $0.radiusMetres == WatchdogDefaults.leaveRadiusMetres })
        #expect(monitor.circles.isEmpty, "no pause region while moving")
    }
}

private extension LocationSample {
    var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }
}
