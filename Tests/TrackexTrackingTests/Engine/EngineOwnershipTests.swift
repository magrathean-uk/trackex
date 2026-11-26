import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// The engine over a scripted source, a commit gate and a zone-observer fake, with its acknowledgements
/// recorded (each probe with the number of points the sink had received at that moment).
@MainActor
final class OwnershipRig {
    let source: ScriptedLocationSource
    let sink: GatedPointSink
    let zones: ScriptedZoneObserver
    let diagnostics = RecordingDiagnostics()
    /// The engine's clock (fixed unless a test moves it).
    let time = TestTime(Fix.start)
    let engine: PhoneTrackingEngine
    private(set) var probes: [(probe: PhoneTrackingEngine.Probe, sinkPoints: Int)] = []

    init(_ source: ScriptedLocationSource, zones: [Zone] = []) {
        self.source = source
        self.zones = ScriptedZoneObserver(zones)
        sink = GatedPointSink(zones: zones.map(\.circle))
        let time = time
        engine = PhoneTrackingEngine(
            source: source, sink: sink, zones: self.zones, diagnostics: diagnostics, state: MemoryEngineState(),
            bootTime: { Fix.bootTime }, now: { time.now })
        engine.probe = { [weak self] probe in
            guard let self else { return }
            probes.append((probe, sink.points.count))
        }
    }

    var probeList: [PhoneTrackingEngine.Probe] { probes.map(\.probe) }

    func sinkPoints(at probe: PhoneTrackingEngine.Probe) -> Int? { probes.first { $0.probe == probe }?.sinkPoints }

    var waits: Int { source.calls.filter { if case .waitUntilOutside = $0 { true } else { false } }.count }

    func zoneTransitions() -> [String] {
        diagnostics.events(.zone).compactMap { if case .string(let s) = $0.fields["transition"] { s } else { nil } }
    }

    func wakes(_ trigger: WakeTrigger) -> Int {
        diagnostics.events(.wake).filter { $0.fields["trigger"] == .string(trigger.rawValue) }.count
    }
}

/// A settable clock for the engine.
final class TestTime: Sendable {
    private let value: Mutex<Date>
    init(_ start: Date) { value = Mutex(start) }
    var now: Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

enum Zones {
    /// Covers 200 m to 400 m north of the origin.
    static let a = Zone(id: id("a1"), name: "a", circle: Fix.zone(north: 300, radius: 100))
    /// Overlaps `a`: 250 m to 450 m north.
    static let b = Zone(id: id("b2"), name: "b", circle: Fix.zone(north: 350, radius: 100))
    static let far = Zone(id: id("c3"), name: "c", circle: Fix.zone(north: 5000, radius: 100))

    private static func id(_ suffix: String) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-0000000000\(suffix)")! }

    static func resized(_ zone: Zone, radius: Double) -> Zone {
        var copy = zone
        copy.circle.radiusMetres = radius
        return copy
    }
}

/// N22 review faults: each test forces one ordering with the fakes' acknowledgements.
@MainActor
@Suite struct EngineOwnershipTests {
    // MARK: Restart drains the stream

    /// Review fault: a slow commit loses the fixes buffered behind it when the stream is restarted.
    @Test func aSlowCommitKeepsEveryBufferedFixBeforeOneReplacementOpens() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50), Fix.event(at: 20, north: 100), Fix.event(at: 30, north: 150)],
            []
        ], holdsOpen: true)
        let rig = OwnershipRig(source)
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("commit held") { rig.sink.isHeld }

        #expect(rig.engine.restart(.watchdog) == .reopening)
        #expect(rig.probeList.contains(.sealed(1)), "the producer is sealed at once")
        await drainTasks()
        #expect(source.updatesCount == 1, "no replacement while the old stream still drains")

        rig.sink.release()
        await settle("replacement") { source.updatesCount == 2 }
        #expect(rig.sink.points.map(\.timestamp) == [0, 10, 20, 30].map(Fix.time), "every buffered fix, in order")
        #expect(rig.sinkPoints(at: .opened(2)) == 4, "all of them reached the sink before the replacement opened")
        #expect(rig.probeList.firstIndex(of: .drained(1))! < rig.probeList.firstIndex(of: .opened(2))!)
        await drainTasks()
        #expect(source.updatesCount == 2, "exactly one replacement")
        #expect(source.calls.filter { $0 == .beginSessions }.count == 1)
        rig.engine.stop()
    }

    /// Re-check fault: the same loss behind a slow zone-entry commit, including usable fixes outside the
    /// zone. With a restart pending the reopen wins; without one the outside fix clears the sleep.
    @Test(arguments: [true, false])
    func aSlowZoneEntryCommitKeepsTheOutsideFixesBehindIt(restart: Bool) async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 100), Fix.event(at: 20, north: 250),
             Fix.event(at: 30, north: 450), Fix.event(at: 40, north: 500)],
            []
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(20) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        #expect(rig.probeList.contains(.sealed(1)), "the inside fix sealed the stream")
        if restart { #expect(rig.engine.restart(.watchdog) == .reopening) }

        rig.sink.release()
        await settle("replacement") { source.updatesCount == 2 }
        #expect(rig.sink.points.map(\.timestamp) == [0, 10, 20, 30, 40].map(Fix.time))
        #expect(rig.sinkPoints(at: .opened(2)) == 5)
        #expect(rig.waits == 0, "the outside fixes cancel the sleep")
        #expect(!rig.engine.isZoneSleeping)
        await drainTasks()
        #expect(source.updatesCount == 2)
        rig.engine.stop()
    }

    // MARK: Natural end

    /// Review fault: a natural end swallowed a restart. Before the engine has seen the end, the restart
    /// reopens after the drain; after it, the engine is idle and the restart starts from idle.
    @Test(arguments: [true, false])
    func aRestartAroundANaturalEndOpensOneReplacementOnTheSameSessions(beforeTheEnd: Bool) async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)], [], []], endsEachStream: true)
        let rig = OwnershipRig(source)
        if beforeTheEnd {
            rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
            rig.engine.start(launch: .user)
            await settle("commit held after the stream ended") { rig.sink.isHeld }
            #expect(rig.engine.isRunning, "the end is not yet delivered to the engine")
            #expect(rig.engine.restart(.watchdog) == .reopening)
            rig.sink.release()
        } else {
            rig.engine.start(launch: .user)
            await settle("ended") { rig.diagnostics.states().contains("ended") }
            #expect(!rig.engine.isRunning)
            #expect(rig.engine.restart(.watchdog) == .started)
        }
        await settle("replacement") { source.updatesCount == 2 }
        await rig.engine.finished()
        #expect(source.updatesCount == 2, "one replacement")
        #expect(source.calls.filter { $0 == .beginSessions }.count == 1, "the sessions are kept")
        #expect(!source.calls.contains(.invalidate))
        #expect(rig.sink.points.map(\.timestamp) == [0, 10].map(Fix.time))
    }

    // MARK: Stale completions

    /// Review fault: an old zone-entry commit returning after stop and start slept the new recording and
    /// cancelled its pump.
    @Test func anOldZoneEntryCommitNeitherSleepsNorStopsTheNewRecording() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)],
            [Fix.event(at: 20, north: 0)]
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        rig.engine.stop()
        rig.engine.start(launch: .user)
        #expect(rig.probeList.contains(.opened(2)))

        rig.sink.release()
        await settle("new stream's fix") { rig.sink.points.contains { $0.timestamp == Fix.time(20) } }
        await drainTasks()
        #expect(!rig.engine.isZoneSleeping)
        #expect(rig.engine.isRunning)
        #expect(rig.waits == 0)
        #expect(source.closedCount == 1, "only the stopped stream was closed")
        source.push(Fix.event(at: 30, north: 60))
        await settle("the new stream keeps processing") { rig.sink.points.contains { $0.timestamp == Fix.time(30) } }
        rig.engine.stop()
    }

    /// Review fault: an old sleep's cleanup cleared the new recording's wait, so editing its zone no
    /// longer woke it.
    @Test func anOldSleepsCleanupLeavesTheNewSleepToItsOwnWake() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)],
            [Fix.event(at: 20, north: 260)],
            []
        ], holdsOpen: true, holdsCancelledWaits: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.engine.start(launch: .user)
        await settle("first sleep") { rig.engine.isZoneSleeping && source.isWaiting }
        rig.engine.stop()
        #expect(source.heldCancelledWaits == 1, "the first wait has not finished cancelling")
        rig.engine.start(launch: .user)
        await settle("second sleep") { rig.engine.isZoneSleeping && source.isWaiting }
        #expect(rig.probeList.contains(.sleepRegistered(2)))

        source.releaseCancelled()
        await drainTasks()
        #expect(rig.engine.isZoneSleeping, "the old wait's end is inert")
        #expect(source.updatesCount == 2)

        rig.zones.publish([Zones.resized(Zones.a, radius: 80)])
        await settle("edit wake") { source.updatesCount == 3 }
        await drainTasks()
        #expect(source.updatesCount == 3, "exactly one edit wake opens a stream")
        #expect(rig.wakes(.zoneChanged) == 1)
        #expect(rig.zoneTransitions() == ["enter", "enter", "exit"])
        rig.engine.stop()
    }

    /// Re-check fault: a delayed initial zone read of the stopped recording reinstated a deleted zone.
    @Test func aDelayedFirstSnapshotOfAnOldRecordingCannotReinstateADeletedZone() async throws {
        let source = ScriptedLocationSource(segments: [[], [Fix.event(at: 0, north: 0)]], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.zones.holdInitial(true)
        rig.engine.start(launch: .user)
        defer {
            rig.engine.stop()
            rig.zones.endAll()
        }
        let retiredObserver = try #require(rig.engine.zoneObserver)
        await settle("first observer waiting for its old list") { rig.zones.isWaitingForHeldList }
        try #require(rig.zones.isWaitingForHeldList)
        rig.engine.stop()
        rig.zones.publish([])
        rig.zones.holdInitial(false)
        rig.engine.start(launch: .user)
        let second = rig.engine.generation
        await settle("B's snapshot") { rig.probeList.contains(.snapshotApplied(generation: second)) }

        rig.zones.releaseAndFinishHeld()
        await retiredObserver.value
        #expect(rig.engine.snapshot?.isEmpty == true, "the retired list did not replace the current snapshot")
        source.push(Fix.event(at: 10, north: 250))
        await settle("fix handled") { rig.sink.points.contains { $0.timestamp == Fix.time(10) } }
        await drainTasks()
        #expect(!rig.engine.isZoneSleeping, "a fix in the deleted zone leaves B awake")
        #expect(rig.waits == 0)
        #expect(rig.zones.zonesCalls == 0, "the engine never calls zones()")
    }

}

/// N22: zone edits, exits and the end of zone observation compete for one sleep token.
@MainActor
@Suite struct EngineZoneEditTests {
    enum Order: CaseIterable { case exitFirst, editFirst, sameTurn }

    @Test(arguments: Order.allCases)
    func anEditAndAnExitWakeTheSleepOnce(order: Order) async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []],
                                            holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.engine.start(launch: .user)
        await settle("sleep") { rig.engine.isZoneSleeping && source.isWaiting }
        switch order {
        case .exitFirst:
            source.exitZones()
            await settle("exit wake") { source.updatesCount == 2 }
            rig.zones.publish([])
        case .editFirst:
            rig.zones.publish([])
            await settle("edit wake") { source.updatesCount == 2 }
            source.exitZones()
        case .sameTurn:
            source.exitZones()
            rig.zones.publish([])
        }
        await drainTasks()
        #expect(source.updatesCount == 2, "one wake per sleep")
        #expect(rig.zoneTransitions() == ["enter", "exit"])
        #expect(!rig.engine.isZoneSleeping)
        rig.engine.stop()
    }

    /// An edit of a candidate's zone during the drain invalidates it, even when the edit is undone.
    @Test func anEditDuringSleepEntryInvalidatesTheCandidateEvenIfRestored() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []],
                                            holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        rig.zones.publish([Zones.resized(Zones.a, radius: 120)])
        await settle("edit applied") { rig.probeList.filter { if case .snapshotApplied = $0 { true } else { false } }.count == 2 }
        rig.zones.publish([Zones.a])
        await settle("restore applied") { rig.probeList.filter { if case .snapshotApplied = $0 { true } else { false } }.count == 3 }
        source.endStream()
        rig.sink.release()
        await settle("reopened") { source.updatesCount == 2 }
        #expect(rig.waits == 0, "no sleep on an invalidated candidate")
        #expect(rig.diagnostics.events(.session).contains { $0.fields["cause"] == .string("sleep_invalidated") })
        rig.engine.stop()
    }

    @Test func overlappingZonesWakeOnAMemberDeletionOrRenameButNotOnAnUnrelatedEdit() async {
        for change in ["delete member", "rename member", "unrelated"] {
            let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 300)], []],
                                                holdsOpen: true)
            let rig = OwnershipRig(source, zones: [Zones.a, Zones.b, Zones.far])
            rig.engine.start(launch: .user)
            await settle("sleep") { rig.engine.isZoneSleeping && source.isWaiting }
            #expect(source.calls.contains(.waitUntilOutside([Zones.a.circle, Zones.b.circle])))
            switch change {
            case "delete member":
                rig.zones.publish([Zones.a, Zones.far])
            case "rename member":
                var renamed = Zones.b
                renamed.name = "b2"
                rig.zones.publish([Zones.a, renamed, Zones.far])
            default:
                rig.zones.publish([Zones.a, Zones.b, Zones.resized(Zones.far, radius: 300)])
            }
            await settle("edit applied") { rig.probeList.filter { if case .snapshotApplied = $0 { true } else { false } }.count == 2 }
            await drainTasks()
            if change == "unrelated" {
                #expect(rig.engine.isZoneSleeping, "an unrelated edit leaves it asleep")
                #expect(source.updatesCount == 1)
            } else {
                #expect(!rig.engine.isZoneSleeping, "\(change) wakes it")
                #expect(source.updatesCount == 2)
                #expect(rig.wakes(.zoneChanged) == 1)
            }
            rig.engine.stop()
        }
    }

    @Test func theEndOfZoneObservationWakesTheSleepItOwned() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []],
                                            holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.engine.start(launch: .user)
        await settle("sleep") { rig.engine.isZoneSleeping }
        rig.zones.endAll()
        await settle("woken") { source.updatesCount == 2 }
        #expect(!rig.engine.isZoneSleeping)
        rig.engine.stop()
    }

    @Test func aBufferedTailOfInsideFixesStillSleepsAfterTheDrain() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250), Fix.event(at: 20, north: 260)], []
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.engine.start(launch: .user)
        await settle("sleep") { rig.engine.isZoneSleeping }
        #expect(rig.sink.points.map(\.timestamp) == [0, 10, 20].map(Fix.time), "the tail is consumed, not dropped")
        #expect(rig.engine.watchdogState.sleepEvidence == Fix.time(20), "the sleep rests on the newest inside fix")
        rig.engine.stop()
    }

    @Test func anExplicitStopBlocksAutomaticRecoveryUntilAUserStartOrATap() async {
        let source = ScriptedLocationSource(segments: [[], [], []], holdsOpen: true)
        let rig = OwnershipRig(source)
        rig.engine.start(launch: .user)
        rig.engine.stop()
        #expect(rig.engine.restart(.watchdog) == .blocked)
        rig.engine.start(launch: .location)
        rig.engine.pauseRegionDidExit(at: nil)
        #expect(!rig.engine.isRunning)
        #expect(source.updatesCount == 1)
        #expect(rig.engine.restart(.tap) == .started)
        #expect(rig.engine.isRunning)
        rig.engine.stop()
        rig.engine.start(launch: .user)
        #expect(rig.engine.isRunning)
        rig.engine.stop()
    }
}
