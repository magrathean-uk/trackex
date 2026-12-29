import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// The real engine and watchdog wired as the app wires them (`AppServices.followTracking`), on a scripted source, a
/// virtual clock and silent zone-monitor and fallback fakes (the scripted wait never exits on its own).
@MainActor
final class ChainRig {
    let rig: OwnershipRig
    let clock: VirtualClock
    let centre: GatedWatchdogCentre
    let episode = InMemoryWatchdogEpisodeStore()
    let log = RecordingLog()
    var lastRecordedAt: Date?
    /// The time of every fix a receipt named, whichever recording it came from.
    private(set) var receiptTimes: [Date] = []
    private(set) var dog: PhoneWatchdog!

    var engine: PhoneTrackingEngine { rig.engine }
    var source: ScriptedLocationSource { rig.source }

    init(
        _ source: ScriptedLocationSource, zones: [Zone] = [], clockStart: Date,
        holdTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { await $0() }
    ) {
        rig = OwnershipRig(source, zones: zones)
        clock = VirtualClock(clockStart)
        centre = GatedWatchdogCentre(clock: clock)
        let engine = rig.engine, clock = clock
        let dog = PhoneWatchdog(
            centre: centre, episode: episode, recentPoint: { [weak self] in self?.lastRecordedAt },
            engineState: { engine.watchdogState }, restart: { engine.restart($0) },
            restoreSleep: { engine.restoreProbedSleep(probe: $0) }, noteOutside: { engine.noteOutsideEvidence(at: $0) },
            settled: { await engine.settled() }, log: log,
            clock: { clock.now }, wait: { try await clock.wait($0) }, holdTime: holdTime)
        self.dog = dog
        // As `AppServices.make`: the watchdog's receipt handler, then the last-point record.
        engine.onRecorded = dog.receipts(recency: { [weak self] fix in
            guard let self else { return }
            if lastRecordedAt.map({ fix.timestamp > $0 }) ?? true { lastRecordedAt = fix.timestamp }
        }, anyFix: { [weak self] fix in self?.receiptTimes.append(fix.timestamp) })
        engine.onActivity = { [weak dog] activity in dog?.trackingActivityChanged(activity) }
        engine.onUsableFix = { [weak dog] in dog?.usableFixReceived() }
    }

    /// Awake and silent at 600 s after one stored fix at 0 s; the fix at 10 s is held, and every later stream stays open
    /// with nothing in it, however often the engine reopens. `holdTime` is the background grant.
    static func silent(
        holdTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { await $0() }
    ) async -> ChainRig {
        let source = ScriptedLocationSource([Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)], holdsOpen: true)
        let chain = ChainRig(source, clockStart: Fix.time(600), holdTime: holdTime)
        chain.engine.start(launch: .user)
        await settle("first fix stored") { chain.lastRecordedAt == Fix.time(0) }
        await chain.dog.notificationsSettled()
        return chain
    }

    /// A region exit with a fix `north` metres up the track, `age` seconds old, or none.
    func exit(north: Double?, age: TimeInterval = 5, accuracy: Double = 10) {
        let fix = north.map { metres in
            WatchdogFix(
                coordinate: Coordinate(latitude: Fix.sample(at: 0, north: metres).latitude, longitude: 20),
                horizontalAccuracy: accuracy, timestamp: clock.now.addingTimeInterval(-age))
        }
        dog.regionDidExit(WatchdogRegionExit(circle: Fix.zone(north: 0, radius: 300), fix: fix))
    }

    /// The watchdog's log without the silent alert's lines, which follow the engine's activity.
    var decisions: [DiagnosticsEvent] {
        log.events.filter { $0.fields["watchdog"] != .string("silent_alert") }
    }

    func watchdogEvents() -> [String] {
        decisions.compactMap { if case .string(let name) = $0.fields["watchdog"] { name } else { nil } }
    }

    /// Waits for grace timer `number`, and for the alert scheduled with it unless the test holds the centre.
    func timer(_ number: Int) async {
        if centre.isHolding { await settle("timer") { clock.installed == number } } else { await settleTimer(number, clock, dog) }
    }

    /// Stopped alerts handed to the notification centre so far.
    var stoppedAdds: Int { centre.base.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.stoppedAlert }.count }

    /// Waits until the expiry has run and the stopped alert shows.
    func alerted(_ what: String = "alert") async {
        await settle(what) { alerts == 1 && episode.isStoppedEpisodeOpen() }
        await dog.notificationsSettled()
    }

    /// Stopped alerts the phone shows now.
    var alerts: Int { centre.delivered.filter { $0.identifier == WatchdogIdentifiers.stoppedAlert }.count }
}

@MainActor
@Suite struct WatchdogChainTests {
    /// Asleep in zone a after a fix at 0 s (stored) and an inside fix at 10 s.
    private func sleepingChain(after seconds: TimeInterval, next: [[LocationEvent]] = [[]]) async -> ChainRig {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)]] + next, holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(seconds))
        chain.engine.start(launch: .user)
        await settle("sleep") { chain.engine.isZoneSleeping && source.isWaiting }
        #expect(chain.lastRecordedAt == Fix.time(0), "the held fix was inserted when the zone entry released it")
        await chain.dog.notificationsSettled()
        return chain
    }

    /// The fixture itself: the first fix is stored, the second held, and stream after stream stays open and silent.
    @Test func theSilentChainStaysSilentHoweverOftenItReopens() async {
        let chain = await ChainRig.silent()
        for opening in 1...8 {
            if opening > 1 { #expect(chain.engine.restart(.tap) == .reopening) }
            await settle("stream \(opening)") { chain.source.updatesCount == opening }
            await drainTasks()
            #expect(chain.engine.isRunning, "stream \(opening) stays open")
            #expect(chain.source.updatesCount == opening, "nothing but the test reopens it")
            #expect(chain.receiptTimes == [Fix.time(0)], "the fix at 10 s is held and no later one comes")
        }
        #expect(chain.lastRecordedAt == Fix.time(0))
        chain.source.push(Fix.event(at: 700, north: 900), Fix.event(at: 710, north: 960))
        await settle("recording again") { chain.receiptTimes.contains(Fix.time(700)) }
        #expect(chain.receiptTimes == [Fix.time(0), Fix.time(10), Fix.time(700)], "the held fix was there all along")
        chain.engine.stop()
    }

    // MARK: Review faults

    /// Review and re-check fault: a fresh outside fix was suppressed by the zone sleep, also within
    /// 120 s of the last point, so a silent zone monitor and fallback left tracking asleep.
    @Test(arguments: [60.0, 121.0])
    func aFreshOutsideFixWakesTheSleepAtOnce(secondsSinceLastPoint: TimeInterval) async {
        let chain = await sleepingChain(after: secondsSinceLastPoint)
        chain.exit(north: 1000)
        #expect(!chain.engine.isZoneSleeping, "woken in the same turn")
        #expect(chain.source.updatesCount == 2)
        #expect(chain.watchdogEvents().last == "exit")
        #expect(chain.decisions.last?.fields["classification"] == .string("outside"))
        chain.engine.stop()
    }

    @Test func insideAndStaleFixesAreControls() async {
        let inside = await sleepingChain(after: 60)
        inside.exit(north: 300)
        #expect(inside.engine.isZoneSleeping, "an inside fix is suppressed")
        #expect(inside.watchdogEvents() == ["suppressed"])
        #expect(inside.decisions.last?.fields["classification"] == .string("inside"))
        inside.engine.stop()

        let stale = await sleepingChain(after: 60)
        stale.exit(north: 1000, age: 200)
        #expect(stale.watchdogEvents() == ["probe"], "a stale fix is unknown: a tentative probe, not an outside wake")
        #expect(stale.decisions.last?.fields["classification"] == .string("unknown"))
        stale.engine.stop()

        let ambiguous = await sleepingChain(after: 60)
        ambiguous.exit(north: 420, accuracy: 50)
        #expect(ambiguous.watchdogEvents() == ["probe"], "within its accuracy of the rim is unknown")
        ambiguous.engine.stop()
    }

    /// Re-check fault: a no-fix exit started a probe, the phone re-slept, and an outside exit during the
    /// grace period was dropped.
    @Test func anOutsideExitAfterAProbeReSleptWakesAtOnceAndPromotesTheRecovery() async {
        let chain = await sleepingChain(after: 300, next: [[Fix.event(at: 20, north: 260)], []])
        chain.exit(north: nil)
        #expect(chain.watchdogEvents() == ["probe"])
        await settle("re-slept after the probe") { chain.engine.isZoneSleeping && chain.source.updatesCount == 2 }
        await chain.timer(1)

        chain.clock.advance(30)
        chain.exit(north: 1000)
        #expect(!chain.engine.isZoneSleeping, "the outside exit wakes immediately")
        #expect(chain.source.updatesCount == 3)
        #expect(chain.watchdogEvents().suffix(2) == ["exit", "promoted"])
        await chain.timer(2)

        chain.clock.advance(30)  // the probe's own deadline
        await drainTasks()
        #expect(chain.alerts == 0, "the retired timer does nothing")
        #expect(!chain.watchdogEvents().contains("inconclusive"))

        chain.clock.advance(30)  // the promoted deadline: awake and silent
        await chain.alerted()
        #expect(chain.stoppedAdds == 1)
        chain.engine.stop()
    }

    /// Re-check minor: a no-fix exit inside a large zone posted a false stopped alert.
    @Test(arguments: [true, false])
    func aNoFixProbeNeverAlertsOnItsOwn(reSleeps: Bool) async {
        let chain = await sleepingChain(after: 300, next: [reSleeps ? [Fix.event(at: 20, north: 260)] : [], []])
        chain.exit(north: nil)
        await chain.timer(1)
        if reSleeps { await settle("re-slept") { chain.engine.isZoneSleeping && chain.source.updatesCount == 2 } }
        await chain.dog.notificationsSettled()
        #expect(chain.stoppedAdds == 0, "nothing is scheduled for a probe either")
        chain.clock.advance(61)
        await settle("expiry") { chain.watchdogEvents().contains("inconclusive") }
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0)
        #expect(!chain.episode.isStoppedEpisodeOpen())
        chain.engine.stop()
    }

    @Test func anAwakeSilentEngineIsReopenedAndAlertsOnceAsTheControl() async {
        let chain = await ChainRig.silent()
        chain.exit(north: 500)
        #expect(chain.watchdogEvents() == ["restart"])
        #expect(chain.decisions.last?.fields["action"] == .string("reopening"), "a running but silent stream is reopened")
        await settle("replacement") { chain.source.updatesCount == 2 }
        await chain.timer(1)
        chain.clock.advance(61)
        await chain.alerted()
        #expect(chain.stoppedAdds == 1)
        chain.engine.stop()
    }

    /// Review fault: a silent replacement could not be retried by a later exit or by "Tap to resume".
    @Test func aSilentReplacementIsRetriedByALaterExitAndByTheTapUntilAStoredFixEndsTheEpisode() async {
        let chain = await ChainRig.silent()
        chain.exit(north: 500)
        await chain.timer(1)
        chain.clock.advance(61)
        await chain.alerted()
        let opened = chain.source.updatesCount

        chain.exit(north: 900)
        #expect(chain.watchdogEvents().last == "retry")
        await settle("retry reopened") { chain.source.updatesCount == opened + 1 }

        #expect(await chain.dog.handleTap(.notRunningWhileMoving) == .rearmTracking)
        #expect(chain.engine.restart(.tap) == .reopening, "the shell's permission-gated restart")
        await settle("tap reopened") { chain.source.updatesCount == opened + 2 }
        #expect(chain.source.calls.filter { $0 == .beginSessions }.count == 1, "the same sessions")
        #expect(chain.clock.installed == 1, "no other timer")
        #expect(chain.stoppedAdds == 1, "no duplicate alert")
        #expect(chain.episode.isStoppedEpisodeOpen(), "the tap leaves the episode open")

        chain.source.push(Fix.event(at: 700, north: 900), Fix.event(at: 710, north: 960))
        await settle("episode closed") { !chain.episode.isStoppedEpisodeOpen() }
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0, "the stored fix took the alert back")
        chain.engine.stop()
    }

    // MARK: Extra cases

    @Test func aStopBeforeExpiryAbandonsTheRecovery() async {
        let chain = await ChainRig.silent()
        chain.exit(north: 500)
        await chain.timer(1)
        chain.engine.stop()
        chain.clock.advance(61)
        await settle("expiry") { chain.watchdogEvents().contains("abandoned") }
        await chain.dog.notificationsSettled()
        #expect(!chain.centre.base.standing.contains(WatchdogIdentifiers.stoppedAlert), "the stop took the scheduled alert back")
        chain.exit(north: 900)
        #expect(chain.watchdogEvents().last == "suppressed", "an explicit stop blocks recovery")
        #expect(!chain.engine.isRunning)
    }

    @Test func aPointRecordedWhileTheAlertIsBeingScheduledLeavesNoAlert() async {
        let chain = await ChainRig.silent()
        chain.centre.holdSchedules()
        chain.exit(north: 500)
        await chain.timer(1)
        await settle("scheduling in flight") { chain.centre.isHeld }
        chain.clock.advance(61)
        await settle("episode opened") { chain.episode.isStoppedEpisodeOpen() }
        chain.source.push(Fix.event(at: 700, north: 900), Fix.event(at: 710, north: 960))
        await settle("episode closed") { !chain.episode.isStoppedEpisodeOpen() }
        chain.centre.release()
        await chain.dog.notificationsSettled()
        #expect(!chain.centre.base.standing.contains(WatchdogIdentifiers.stoppedAlert), "the removal ran after the scheduling it overtook")
    }

    /// The receipt names the fix actually inserted: a held fix released by an excluded input is older
    /// than the recovery and cannot end it; the engine sleeps on the newer inside fix instead.
    /// The grace timer is installed only after the re-sleep, so time may move on only once it is there.
    @Test func aReceiptOfOnlyAHeldOrRimPointIsNoRecovery() async {
        let installs = Flag()
        let source = ScriptedLocationSource(segments: [[Fix.event(at: 0, north: 0)], [Fix.event(at: 210, north: 250)], []],
                                            holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(200), holdTime: { body in
            await settle("installation allowed") { installs.isSet }
            await body()
        })
        chain.engine.start(launch: .user)
        await settle("first fix committed") { chain.rig.sink.points.count == 1 }
        #expect(chain.lastRecordedAt == nil, "the fix is held, not inserted")
        chain.exit(north: 500)
        #expect(chain.watchdogEvents() == ["restart"])
        await settle("re-slept") { chain.engine.isZoneSleeping }
        #expect(chain.lastRecordedAt == Fix.time(0), "the held fix was inserted with the rim point")
        #expect(!chain.watchdogEvents().contains("self_restarted"), "an old held fix is no recovery")
        #expect(chain.clock.installed == 0, "the installation is late")
        installs.set()
        await chain.timer(1)
        chain.clock.advance(61)
        await settle("expiry") { chain.watchdogEvents().contains("re_slept") }
        await chain.dog.notificationsSettled()
        #expect(!chain.centre.base.standing.contains(WatchdogIdentifiers.stoppedAlert), "a newer inside fix is a legitimate sleep")
        chain.engine.stop()
    }
}
