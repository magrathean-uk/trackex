import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// N22 fix round 3 (Codex re-check 2 of task/post-r1-trk), under DEC-057: where a decision cannot be
/// re-validated, take the path that keeps a stream or an alert deadline armed. Each test forces one
/// ordering with the fakes' acknowledgements, on the real engine and watchdog wired as the app wires them.
@MainActor
@Suite struct FailSafeTests {
    /// Asleep in zone a after a stored fix at 0 s and an inside fix at 10 s; the clock reads `seconds`.
    private func sleepingChain(after seconds: TimeInterval, next: [[LocationEvent]]) async -> ChainRig {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)]] + next, holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(seconds))
        chain.engine.start(launch: .user)
        await settle("sleep") { chain.engine.isZoneSleeping && source.isWaiting }
        return chain
    }

    /// Awake and silent at 600 s after one stored fix at 0 s; every later stream stays silent.
    private func silentChain() async -> ChainRig {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)], [], [], [], [], []], holdsOpen: true)
        let chain = ChainRig(source, clockStart: Fix.time(600))
        chain.engine.start(launch: .user)
        await settle("first fix stored") { chain.lastRecordedAt == Fix.time(0) }
        return chain
    }

    private func stoppedAlertsScheduled(_ chain: ChainRig) -> Int {
        chain.centre.base.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.stoppedAlert }.count
    }

    // MARK: Blocker: a stand-in fix is re-checked against the candidate the drain ends with

    /// The drain heads for zone a (fix at 10 s) while its zone-entry commit is held; a buffered fix at 20 s
    /// inside b and outside a will replace the candidate. An unheard fix inside a and outside b arrives
    /// first: it says nothing against a, but the drain keeps it and re-checks it against b before it
    /// sleeps. Newer than b's fix (30 s) it reopens; older (15 s) it is the control, and b's sleep stands.
    @Test(arguments: [30.0, 15.0])
    func aStandInFixIsRecheckedAgainstTheCandidateTheDrainEndsWith(at seconds: TimeInterval) async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 220), Fix.event(at: 20, north: 440)], [], []
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a, Zones.b])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        #expect(rig.engine.watchdogState.sleepingCircles == [Zones.a.circle])
        rig.engine.recover(unheard: UnheardLocationEvent(sample: Fix.sample(at: seconds, north: 220), epoch: source.epoch))
        #expect(rig.engine.watchdogState.phase == .settling, "inside the candidate a: no decision yet")

        rig.sink.release()
        if seconds > 20 {
            await settle("reopened instead of sleeping outside b") { source.updatesCount == 2 }
            #expect(!rig.engine.isZoneSleeping)
            #expect(rig.zoneTransitions().contains("unheard_exit"))
        } else {
            await settle("asleep in b") { rig.engine.isZoneSleeping }
            await drainTasks()
            #expect(source.updatesCount == 1)
        }
        rig.engine.stop()
    }

    /// N22 fix round 4: the same drain receives a precise stand-in fix at 30 s confidently outside b, then a
    /// newer one at 40 s too imprecise to say anything about b. The newer fix does not replace the precise
    /// one: the drain still reopens instead of sleeping in b.
    @Test func anImpreciseStandInFixDoesNotHideAPreciseOneOutsideTheFinalCandidate() async {
        let source = ScriptedLocationSource(segments: [
            [Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 220), Fix.event(at: 20, north: 440)], [], []
        ], holdsOpen: true)
        let rig = OwnershipRig(source, zones: [Zones.a, Zones.b])
        rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        rig.engine.start(launch: .user)
        await settle("zone-entry commit held") { rig.sink.isHeld }
        rig.engine.recover(unheard: UnheardLocationEvent(sample: Fix.sample(at: 30, north: 220), epoch: source.epoch))
        rig.engine.recover(unheard: UnheardLocationEvent(
            sample: Fix.sample(at: 40, north: 220, accuracy: 100), epoch: source.epoch))
        #expect(rig.engine.watchdogState.phase == .settling, "both inside the candidate a: no decision yet")

        rig.sink.release()
        await settle("reopened instead of sleeping outside b") { source.updatesCount == 2 }
        #expect(!rig.engine.isZoneSleeping)
        #expect(rig.zoneTransitions().contains("unheard_exit"))
        rig.engine.stop()
    }

    // MARK: Major: the expiry's wait for a settling drain is bounded

    /// A confirmed recovery's replacement enters zone a and its zone-entry commit stays held (a long write
    /// ahead of it). The expiry waits for the drain only until its short deadline, then decides on a state
    /// that is still settling: that is no sleep, so the alert goes out inside the background grant.
    @Test func anExpiryWaitsForASettlingDrainOnlyUntilItsDeadline() async {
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
        await settle("timer") { chain.clock.installed == 1 }
        chain.clock.advance(61)
        await settle("settle deadline armed") { chain.clock.installed == 2 }

        chain.clock.advance(TimeInterval(PhoneWatchdog.settleSeconds))
        await settle("expiry decided without the drain") {
            chain.watchdogEvents().contains("alert") || chain.watchdogEvents().contains("re_slept")
        }
        #expect(!chain.watchdogEvents().contains("re_slept"), "still settling is not a sleep")
        #expect(chain.engine.watchdogState.phase == .settling)
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 1)
        chain.rig.sink.release()
        chain.engine.stop()
    }

    /// A new drain starts before the expiry resumes on every round: after the last round the engine is
    /// still settling, on evidence newer than the exit. That is not `re_slept`.
    @Test func aDrainStillSettlingAfterTheLastRoundIsNoSleep() async {
        let clock = VirtualClock(Fix.time(600)), centre = FakeWatchdogCentre(), log = RecordingLog()
        let rounds = Rounds()
        let dog = PhoneWatchdog(
            centre: centre, recentPoint: { Fix.time(0) },
            engineState: {
                WatchdogEngineState(
                    phase: .settling, sleepingCircles: [Zones.a.circle], sleepEvidence: Fix.time(605), generation: 1)
            },
            restart: { _ in .reopening }, settled: { rounds.count += 1 }, log: log,
            clock: { clock.now }, wait: { try await clock.wait($0) })
        dog.regionDidExit(WatchdogRegionExit(
            circle: Fix.zone(north: 0, radius: 300),
            fix: WatchdogFix(
                coordinate: Coordinate(latitude: Fix.sample(at: 0, north: 1000).latitude, longitude: 20),
                horizontalAccuracy: 10, timestamp: clock.now.addingTimeInterval(-5))))
        await settle("timer") { clock.installed == 1 }
        clock.advance(61)
        await settle("expiry decided") {
            log.events.contains { $0.fields["watchdog"] == .string("alert") || $0.fields["watchdog"] == .string("re_slept") }
        }
        #expect(rounds.count == PhoneWatchdog.settleRounds)
        #expect(!log.events.contains { $0.fields["watchdog"] == .string("re_slept") })
        await dog.notificationsSettled()
        #expect(centre.delivered.map(\.identifier) == [WatchdogIdentifiers.stoppedAlert])
    }

    // MARK: Major: Stop and exit while the alert is being scheduled

    /// The shell awaits the watchdog's stop before it exits: the episode closes at the stop, and the task
    /// it returns ends only after the alert being scheduled has been removed again. A later recording's
    /// episode is not reconciled away.
    @Test func theWatchdogsStopRetiresAnAlertBeingScheduledBeforeTheShellExits() async {
        let chain = await silentChain()
        chain.exit(north: 500)
        await settle("timer") { chain.clock.installed == 1 }
        chain.centre.holdSchedules()
        chain.clock.advance(61)
        await settle("scheduling in flight") { chain.centre.isHeld }

        chain.engine.stop()
        let stopping = chain.dog.trackingStopped()
        #expect(!chain.episode.isStoppedEpisodeOpen(), "closed at the stop, not when the call returns")
        #expect(chain.episode.isStopPending())
        chain.centre.release()
        await stopping.value
        #expect(chain.alerts == 0, "removed before the shell may exit")

        chain.engine.start(launch: .user)
        chain.exit(north: 500)
        await settle("next timer") { chain.clock.installed == 2 }
        chain.clock.advance(61)
        await settle("next alert") { chain.alerts == 1 }
        #expect(!chain.episode.isStopPending(), "a later episode survives the next launch")
        chain.engine.stop()
    }

    /// The process died before the stop's removal ran: the next launch removes the delivered alert and
    /// its persisted episode. Without an explicit stop the inherited episode stays (the control).
    @Test(arguments: [true, false])
    func aLaunchAfterAnExplicitStopRemovesTheStoppedAlertAndItsEpisode(stopped: Bool) async {
        let centre = FakeWatchdogCentre(), store = InMemoryWatchdogEpisodeStore()
        await centre.schedule(WatchdogNotification(
            identifier: WatchdogIdentifiers.stoppedAlert, reason: .notRunningWhileMoving, title: "", body: "",
            trigger: .immediate))
        store.setStoppedEpisodeOpen(true)
        store.setStopPending(stopped)
        let dog = PhoneWatchdog(centre: centre, episode: store)
        await dog.appDidLaunch(authorization: .always)
        #expect(store.isStoppedEpisodeOpen() == !stopped)
        #expect(centre.delivered.contains { $0.identifier == WatchdogIdentifiers.stoppedAlert } == !stopped)
        #expect(!store.isStopPending())
    }

    // MARK: Major: every recording has its own alert deadline; no episode is left without an owner

    /// A's stream gives up after A's alert. The next qualifying exit retries under A's episode and starts
    /// recording B from idle: B gets its own grace period and its own alert.
    @Test func aRecordingStartedByARetryGetsItsOwnAlertDeadline() async {
        let chain = await silentChain()
        chain.exit(north: 500)
        await settle("A's timer") { chain.clock.installed == 1 }
        chain.clock.advance(61)
        await settle("A's alert") { chain.alerts == 1 }
        chain.source.endStream()
        await settle("A gave up") { !chain.engine.isRunning }

        chain.exit(north: 900)
        #expect(chain.watchdogEvents().last == "retry")
        #expect(chain.engine.isRunning, "the retry started B")
        await settle("B's own timer") { chain.clock.installed == 2 }
        chain.clock.advance(61)
        await settle("B's alert") { stoppedAlertsScheduled(chain) == 2 }
        chain.engine.stop()
    }

    /// An episode left open by an earlier process is adopted by the recording that sees it: it counts once
    /// for that recording, and the next recording's exit is not suppressed by it.
    @Test func anInheritedEpisodeIsAdoptedByTheCurrentRecordingAndNotByTheNext() async {
        let chain = await silentChain()
        chain.episode.setStoppedEpisodeOpen(true)
        chain.exit(north: 500)
        #expect(chain.watchdogEvents().last == "retry", "counted once for the recording that inherited it")
        #expect(chain.clock.installed == 0)

        chain.engine.stop()
        chain.engine.start(launch: .user)
        chain.exit(north: 900)
        #expect(chain.watchdogEvents().last == "restart", "B's exit is not suppressed by A's episode")
        await settle("B's timer") { chain.clock.installed == 1 }
        chain.clock.advance(61)
        await settle("B's alert") { stoppedAlertsScheduled(chain) == 1 }
        chain.engine.stop()
    }

    /// DEC-057 beyond the findings: A's recovery is armed when A's stream gives up and a foreground
    /// activation starts B, which stays silent. A's expiry cannot decide for B, so B gets its own deadline
    /// instead of the recovery being abandoned.
    @Test func aRecordingStartedDuringAnotherRecordingsGraceGetsItsOwnDeadline() async {
        let chain = await silentChain()
        chain.exit(north: 500)
        await settle("A's timer") { chain.clock.installed == 1 }
        // The restart's stream may open after the timer is installed; end that stream, not the closed one.
        await settle("A's stream") { chain.source.updatesCount == 2 }
        chain.source.endStream()
        await settle("A gave up") { !chain.engine.isRunning }
        chain.engine.recover(.foreground)
        #expect(chain.engine.isRunning, "B started")
        chain.clock.advance(61)
        await settle("B's deadline") { chain.watchdogEvents().contains("rearmed") }
        #expect(!chain.watchdogEvents().contains("abandoned"))
        await settle("B's timer") { chain.clock.installed == 2 }
        chain.clock.advance(61)
        await settle("B's alert") { chain.alerts == 1 }
        chain.engine.stop()
    }

    // MARK: Major: the watchdog observes the end of the engine's probe

    /// An unknown exit starts a probe; an edit of the probed zone ends it while the replacement stays
    /// silent. The watchdog falls back to an ordinary armed deadline: a second qualifying exit is not
    /// classified against an empty set, and the expiry alerts instead of restoring a retired probe.
    @Test func anEditThatEndsTheProbeLeavesAnOrdinaryArmedDeadline() async {
        let chain = await sleepingChain(after: 300, next: [[], []])
        chain.exit(north: nil)
        #expect(chain.watchdogEvents() == ["probe"])
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await settle("probe timer") { chain.clock.installed == 1 }
        chain.rig.zones.publish([Zones.resized(Zones.a, radius: 120)])
        await settle("edit applied") { chain.rig.snapshots == 2 }
        #expect(chain.engine.watchdogState.probe == nil, "the edit ended the engine's probe")

        chain.exit(north: 600)
        #expect(chain.log.events.last?.fields["reason"] == .string("recovering"), "an armed deadline, not a probe")
        #expect(chain.log.events.last?.fields["classification"] == nil, "no classification against an empty set")
        chain.clock.advance(61)
        await settle("expiry") {
            chain.watchdogEvents().contains("alert") || chain.watchdogEvents().contains("inconclusive")
        }
        #expect(!chain.watchdogEvents().contains("inconclusive"))
        #expect(!chain.rig.zoneTransitions().contains("restore"))
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 1)
        chain.engine.stop()
    }
}

@MainActor
private final class Rounds {
    var count = 0
}
