import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// N22 fix round 2 (Codex re-check of task/post-r1-trk): each fault is a decision taken on state read before
/// an await or a queued step, after something changed in between. Each test forces that ordering with the
/// fakes' acknowledgements, on the real engine and watchdog wired as the app wires them.
@MainActor
@Suite struct AwaitBoundaryTests {
    /// Asleep in zone a after a stored fix at 0 s and an inside fix at 10 s; the clock reads `seconds`.
    private func sleepingChain(after seconds: TimeInterval, next: [[LocationEvent]]) async -> ChainRig {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)]] + next, holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(seconds))
        chain.engine.start(launch: .user)
        await settle("sleep") { chain.engine.isZoneSleeping && source.isWaiting }
        await chain.dog.notificationsSettled()
        return chain
    }

    // MARK: Blocker: no gap without an exit signal while a probed sleep is restored

    /// The probe's replacement stays silent and the sleep is restored. A significant-change fix arrives after
    /// the replacement was sealed and before the restored sleep's fallback subscribed, so no subscription
    /// hears it; the zone monitor stays silent. An outside fix newer than the sleep's evidence wakes it; an
    /// inside fix and an older outside fix are the controls.
    @Test(arguments: zip([1000.0, 300.0, 1000.0], [350.0, 350.0, 5.0]))
    func aRestoredSleepActsOnAFixNoSubscriptionHeard(north: Double, at seconds: TimeInterval) async {
        let chain = await sleepingChain(after: 300, next: [[], [], []])
        chain.exit(north: nil)
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await chain.timer(1)
        chain.clock.advance(61)
        await settle("restore") { chain.rig.zoneTransitions().contains("restore") }
        chain.engine.recover(unheard: UnheardLocationEvent(
            sample: Fix.sample(at: seconds, north: north), epoch: chain.source.epoch))
        if north > 400, seconds > 10 {
            await settle("woken by the unheard fix") { chain.source.updatesCount == 3 }
            #expect(!chain.engine.isZoneSleeping)
        } else {
            await settle("asleep") { chain.engine.isZoneSleeping }
            await drainTasks()
            #expect(chain.source.updatesCount == 2)
        }
        chain.engine.stop()
    }

    // MARK: Finding 5 (still open): a probe of a drain that outlasts its grace period

    @Test func aProbeOfADrainThatOutlastsItsGraceReturnsToTheSleep() async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], [], []], holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(300))
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        chain.engine.start(launch: .user)
        await settle("zone-entry commit held") { chain.rig.sink.isHeld }
        chain.exit(north: nil)
        #expect(chain.watchdogEvents() == ["probe"])
        await chain.timer(1)
        chain.clock.advance(61)
        await settle("expiry") { chain.watchdogEvents().contains("inconclusive") }

        chain.rig.sink.release()
        await settle("asleep") { chain.engine.isZoneSleeping && source.isWaiting }
        await drainTasks()
        #expect(source.updatesCount == 1, "no silent replacement without a timer or a zone wait")
        #expect(chain.rig.waits == 1)
        chain.engine.stop()
    }

    // MARK: Expiry never decides on a settling drain

    /// A confirmed recovery's replacement enters zone a after the exit, and its zone-entry commit is held
    /// through expiry. An edit then invalidates the candidate, so the drain opens a silent replacement:
    /// the expiry decides on that outcome and alerts, instead of accepting the unsettled candidate.
    @Test func anExpiryDuringASettlingDrainDecidesOnTheDrainsOutcome() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)],
            [Fix.event(at: 605, north: 250)],
            []
        ], holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(600))
        chain.engine.start(launch: .user)
        await settle("first fix stored") { chain.lastRecordedAt == Fix.time(0) }
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(605) } }
        chain.exit(north: 500)
        #expect(chain.watchdogEvents() == ["restart"])
        await settle("zone-entry commit held") { chain.rig.sink.isHeld }
        #expect(chain.engine.watchdogState.phase == .settling)
        await chain.timer(1)
        chain.clock.advance(61)
        await drainTasks()

        chain.rig.zones.publish([Zones.resized(Zones.a, radius: 120)])
        await settle("edit applied") { chain.rig.snapshots == 2 }
        chain.rig.sink.release()
        await settle("silent replacement") { source.updatesCount == 3 }
        await settle("expiry decided") {
            chain.watchdogEvents().contains("alert") || chain.watchdogEvents().contains("re_slept")
        }
        #expect(!chain.watchdogEvents().contains("re_slept"))
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 1)
        chain.engine.stop()
    }

    @Test func anExpiryDuringASettlingDrainThatSleepsAcceptsTheSleep() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)],
            [Fix.event(at: 605, north: 250)],
            []
        ], holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(600))
        chain.engine.start(launch: .user)
        await settle("first fix stored") { chain.lastRecordedAt == Fix.time(0) }
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(605) } }
        chain.exit(north: 500)
        await settle("zone-entry commit held") { chain.rig.sink.isHeld }
        await chain.timer(1)
        chain.clock.advance(61)
        await drainTasks()
        chain.rig.sink.release()
        await settle("expiry decided") { chain.watchdogEvents().contains("re_slept") }
        #expect(chain.engine.isZoneSleeping)
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0)
        chain.engine.stop()
    }

    // MARK: The probe's zones come from the engine's current state

    /// A probe starts against zone a while the zone-entry commit is held; a newer buffered fix switches the
    /// drain's candidate to zone b. An exit inside b and outside a cannot promote the probe.
    @Test func aProbeIsClassifiedAgainstTheZonesItsDrainEndedWith() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 220), Fix.event(at: 20, north: 440)], [], [], []
        ], holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a, Zones.b], clockStart: Fix.time(300))
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        chain.engine.start(launch: .user)
        await settle("zone-entry commit held") { chain.rig.sink.isHeld }
        chain.exit(north: nil)
        #expect(chain.watchdogEvents() == ["probe"])
        chain.rig.sink.release()
        await settle("probe replacement") { source.updatesCount == 2 }
        await chain.timer(1)

        chain.exit(north: 420)
        #expect(!chain.watchdogEvents().contains("promoted"), "inside b, where the probe now rests")
        #expect(chain.watchdogEvents().last == "suppressed")
        chain.clock.advance(61)
        await settle("expiry") {
            chain.watchdogEvents().contains("inconclusive") || chain.watchdogEvents().contains("alert")
        }
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0)
        chain.engine.stop()
    }

    // MARK: An edit of a probed zone ends the probe for good

    /// Fix round 3 (DEC-057): the ended probe leaves its silent replacement with an ordinary armed deadline,
    /// so the expiry alerts instead of ending inconclusive.
    @Test func anEditOfAProbedZoneEndsTheProbeEvenIfTheRecordIsRestored() async {
        let chain = await sleepingChain(after: 300, next: [[], []])
        chain.exit(north: nil)
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await chain.timer(1)
        chain.rig.zones.publish([Zones.resized(Zones.a, radius: 120)])
        await settle("edit applied") { chain.rig.snapshots == 2 }
        chain.rig.zones.publish([Zones.a])
        await settle("restore applied") { chain.rig.snapshots == 3 }
        chain.clock.advance(61)
        await settle("expiry") {
            chain.watchdogEvents().contains("alert") || chain.watchdogEvents().contains("inconclusive")
        }
        await drainTasks()
        #expect(!chain.watchdogEvents().contains("inconclusive"))
        #expect(!chain.rig.zoneTransitions().contains("restore"), "no sleep on pre-edit evidence")
        #expect(!chain.engine.isZoneSleeping)
        #expect(chain.rig.waits == 1)
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 1)
        chain.engine.stop()
    }

    // MARK: Episodes belong to their recording

    /// A's alert is queued behind another notification operation when B starts. B's qualifying exit is not
    /// a retry under A's episode: it gets its own grace period, and its own alert once A's is retired.
    @Test func anOlderRecordingsQueuedAlertNeitherBlocksNorIsInheritedByTheNextRecording() async {
        let chain = await ChainRig.silent()
        chain.exit(north: 500)
        await chain.timer(1)
        let centre = chain.centre
        centre.holdSchedules()
        chain.dog.enqueueNotification {
            await centre.schedule(WatchdogNotification(
                identifier: WatchdogIdentifiers.locationAlert, reason: .locationOff, title: "", body: "", trigger: .immediate))
        }
        await settle("earlier operation in flight") { centre.isHeld }
        chain.clock.advance(61)
        await settle("A's alert decided") { chain.watchdogEvents().contains("alert") }

        chain.engine.stop()
        chain.engine.start(launch: .user)
        chain.exit(north: 500)
        #expect(chain.watchdogEvents().last == "restart", "B's exit is not a retry under A's episode")
        await chain.timer(2)
        centre.release()
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0, "A's alert is retired with A")
        chain.clock.advance(61)
        await chain.alerted("B's alert")
        chain.engine.stop()
    }

    // MARK: Finding 9 (still open): a stop during the notification centre call

    @Test func aStopDuringAlertSchedulingTakesTheDeliveredAlertBack() async {
        let chain = await ChainRig.silent()
        chain.centre.holdSchedules()
        chain.exit(north: 500)
        await chain.timer(1)
        await settle("scheduling in flight") { chain.centre.isHeld }
        chain.clock.advance(61)
        await settle("episode opened") { chain.episode.isStoppedEpisodeOpen() }
        chain.engine.stop()
        chain.centre.release()
        await chain.dog.notificationsSettled()
        #expect(!chain.centre.base.standing.contains(WatchdogIdentifiers.stoppedAlert),
                "the stopped recording's alert is removed once the call returns")
        #expect(!chain.episode.isStoppedEpisodeOpen())
    }

    /// The add at the exit is refused, so the expiry posts the alert itself. It is delivered, and the stop comes before
    /// that call returns: only the check after the call can take the alert back.
    @Test func aStopAfterDeliveryButBeforeTheCallReturnsTakesTheAlertBack() async {
        let chain = await ChainRig.silent()
        chain.centre.base.failNextAdds(1)
        chain.exit(north: 500)
        await chain.timer(1)
        #expect(chain.stoppedAdds == 0, "the add at the exit was refused")
        chain.centre.holdAfterAdd()
        chain.clock.advance(61)
        await settle("delivered, completion held") { chain.centre.isHeld }
        #expect(chain.alerts == 1)
        #expect(chain.episode.isStoppedEpisodeOpen())
        chain.engine.stop()
        await drainTasks()
        #expect(chain.alerts == 1, "the stop alone does not take it back")
        chain.centre.release()
        await chain.dog.notificationsSettled()
        #expect(!chain.centre.base.standing.contains(WatchdogIdentifiers.stoppedAlert), "taken back once the call returns")
        #expect(!chain.episode.isStoppedEpisodeOpen())
        #expect(chain.stoppedAdds == 1)
    }

    // MARK: Unheard events carry the stream identity they observed

    /// Two unheard events queue while nothing streams. The first starts a recording; the second was
    /// observed before that stream subscribed and leaves it alone.
    @Test func aSecondUnheardEventFromBeforeTheNewStreamLeavesItAlone() async {
        let source = ScriptedLocationSource(segments: [[], [], []], holdsOpen: false, endsEachStream: true)
        let rig = OwnershipRig(source)
        rig.engine.start(launch: .user)
        await settle("ended") { rig.diagnostics.states().contains("ended") }
        let observed = UnheardLocationEvent(sample: nil, epoch: source.epoch)
        rig.engine.recover(unheard: observed)
        #expect(source.updatesCount == 2)
        rig.engine.recover(unheard: observed)
        await drainTasks()
        #expect(source.updatesCount == 2)
        #expect(source.closedCount == 0, "the replacement is not sealed")
        await rig.engine.finished()
    }
}
