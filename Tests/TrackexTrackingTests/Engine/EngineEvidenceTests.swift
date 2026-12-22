import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// N22 fix round (Codex review of task/post-r1-trk): sleep evidence only moves forward in time, and the
/// shell's automatic recoveries go through the engine.
@MainActor
@Suite struct EngineEvidenceTests {
    // MARK: Finding 3: an older inside fix cannot undo newer outside evidence

    /// The buffered tail holds a newer outside fix, then an older inside fix from the other feed.
    @Test func anOlderInsideFixCannotUndoANewerOutsideFixInTheDrain() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250), Fix.event(at: 30, north: 500),
             Fix.event(at: 20, north: 260)],
            []
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.engine.start(launch: .user)
        await settle("replacement") { source.updatesCount == 2 }
        await drainTasks()
        #expect(rig.waits == 0, "no sleep after a newer fix outside")
        #expect(!rig.engine.isZoneSleeping)
        #expect(rig.diagnostics.events(.session).contains { $0.fields["cause"] == .string("sleep_cleared") })
        rig.engine.stop()
    }

    /// An edit invalidates the candidate during the drain and is then undone; an older inside fix in the
    /// tail cannot make a fresh candidate that slips past the invalidation.
    @Test func anOlderInsideFixCannotReviveACandidateInvalidatedByARestoredEdit() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 20, north: 250), Fix.event(at: 10, north: 260)],
            []
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(20) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        rig.zones.publish([Zones.resized(Zones.a, radius: 120)])
        await settle("edit applied") { rig.snapshots == 2 }
        rig.zones.publish([Zones.a])
        await settle("restore applied") { rig.snapshots == 3 }
        rig.sink.release()
        await settle("reopened") { source.updatesCount == 2 }
        #expect(rig.waits == 0)
        #expect(rig.diagnostics.events(.session).contains { $0.fields["cause"] == .string("sleep_invalidated") })
        rig.engine.stop()
    }

    // MARK: Finding 2: a natural end cannot swallow the shell's recovery wake

    /// The producer ended on its own and unsubscribed; a significant-change event finds no subscriber and
    /// the shell asks for recovery while the consumer is still on its tail.
    @Test func anUnheardEventWhileAnEndedStreamDrainsReopensIt() async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)], [], []], endsEachStream: true)
        let rig = OwnershipRig(source)
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("tail commit held after the producer ended") { rig.sink.isHeld }
        #expect(rig.engine.isRunning, "the end is not yet delivered to the engine")
        rig.engine.recover(.unheardEvent)
        rig.sink.release()
        await settle("replacement") { source.updatesCount == 2 }
        await rig.engine.finished()
        #expect(source.updatesCount == 2, "one replacement")
        #expect(source.calls.filter { $0 == .beginSessions }.count == 1, "the same sessions")
        #expect(rig.sink.points.map(\.timestamp) == [0, 10].map(Fix.time))
    }

    @Test func anUnheardEventWhileDrainingTowardsASleepLeavesTheSleep() async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        rig.engine.recover(.unheardEvent)
        rig.sink.release()
        await settle("sleep") { rig.engine.isZoneSleeping }
        #expect(source.updatesCount == 1)
        rig.engine.stop()
    }

    // MARK: Finding 11: foreground activation cannot undo an explicit stop

    @Test func aForegroundActivationOrUnheardEventAfterAnExplicitStopDoesNotRecord() async {
        let source = ScriptedLocationSource(segments: [[], [], []], holdsOpen: true)
        let rig = OwnershipRig(source)
        rig.engine.start(launch: .user)
        rig.engine.stop()
        rig.engine.recover(.foreground)
        rig.engine.recover(.unheardEvent)
        #expect(!rig.engine.isRunning, "neither is an authorised start")
        #expect(source.updatesCount == 1)
        #expect(rig.diagnostics.states().filter { $0 == "start_blocked" }.count == 2)
        rig.engine.start(launch: .user)
        #expect(rig.engine.isRunning, "an authorised start still records")
        rig.engine.stop()
    }

    @Test func aForegroundActivationStartsAnEngineThatEndedOnItsOwn() async {
        let source = ScriptedLocationSource(segments: [[], []], endsEachStream: true)
        let rig = OwnershipRig(source)
        rig.engine.start(launch: .user)
        await settle("ended") { rig.diagnostics.states().contains("ended") }
        rig.engine.recover(.foreground)
        #expect(source.updatesCount == 2)
        await rig.engine.finished()
    }

    // MARK: Finding 5: foreground activation reopens a stream that never delivered a fix

    @Test func aForegroundActivationReopensAStreamThatNeverDeliveredAFix() async {
        let source = ScriptedLocationSource(segments: [[], []], holdsOpen: true)
        let rig = OwnershipRig(source)
        rig.engine.start(launch: .user)
        await drainTasks()
        rig.engine.recover(.foreground)
        await drainTasks()
        #expect(source.updatesCount == 1, "a stream just opened is given time")
        rig.time.advance(61)
        rig.engine.recover(.foreground)
        await settle("reopened") { source.updatesCount == 2 }
        rig.engine.stop()

        let healthy = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], []], holdsOpen: true)
        let control = OwnershipRig(healthy)
        control.engine.start(launch: .user)
        await settle("fix handled") { control.sink.points.count == 1 }
        control.time.advance(61)
        control.engine.recover(.foreground)
        await drainTasks()
        #expect(healthy.updatesCount == 1, "a stream that delivers fixes is left alone")
        control.engine.stop()
    }

    @Test func aForegroundActivationReopensAStreamThatWentSilentAfterItsFixesButNotAPausedOne() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], []], holdsOpen: true)
        let rig = OwnershipRig(source)
        rig.engine.start(launch: .user)
        await settle("fix handled") { rig.sink.points.count == 1 }
        rig.time.advance(121)
        rig.engine.recover(.foreground)
        await settle("reopened") { source.updatesCount == 2 }
        rig.engine.stop()

        let resting = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), .stationary(true)], []], holdsOpen: true)
        let paused = OwnershipRig(resting)
        paused.engine.start(launch: .user)
        await settle("paused") { paused.engine.pipeline.isStationary }
        paused.time.advance(900)
        paused.engine.recover(.foreground)
        await drainTasks()
        #expect(resting.updatesCount == 1, "a pause delivers no fixes")
        paused.engine.stop()
    }

    /// Settings stands on this evidence, wired in the shell as here: a stream that ends or is replaced keeps no
    /// "Recording" from before.
    @Test func aStreamThatEndsAndIsRecoveredShowsNoOlderEvidence() async {
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], []], holdsOpen: true)
        let rig = OwnershipRig(source)
        var evidence = TrackingEvidence()
        rig.engine.onRunChange = { running in
            if running { evidence.engineStarted(at: rig.time.now) } else { evidence.engineStopped(at: rig.time.now) }
        }
        rig.engine.start(launch: .user)
        await settle("fix handled") { rig.sink.points.count == 1 }
        evidence.pointSaved(at: rig.time.now)
        #expect(evidence.live(engineRunning: rig.engine.isRunning) == .recording(savedAt: Fix.start))
        rig.time.advance(10)
        source.endStream()
        await settle("ended") { !rig.engine.isRunning }
        #expect(evidence.live(engineRunning: rig.engine.isRunning) == .notRunning)
        rig.time.advance(10)
        rig.engine.recover(.foreground)
        #expect(evidence.live(engineRunning: rig.engine.isRunning) == .waitingForFix)
        rig.engine.stop()
    }
}

extension OwnershipRig {
    var snapshots: Int { probeList.filter { if case .snapshotApplied = $0 { true } else { false } }.count }
}
