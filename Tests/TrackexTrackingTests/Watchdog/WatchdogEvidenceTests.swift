import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// N22 fix round (Codex review of task/post-r1-trk): the watchdog's evidence, its alert queue and its
/// background grant, on the real engine and watchdog wired as the app wires them.
@MainActor
@Suite struct WatchdogEvidenceTests {
    /// Asleep in zone a after a stored fix at 0 s and an inside fix at 10 s; the clock reads `seconds`.
    private func sleepingChain(after seconds: TimeInterval, next: [[LocationEvent]]) async -> ChainRig {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)]] + next, holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(seconds))
        chain.engine.start(launch: .user)
        await settle("sleep") { chain.engine.isZoneSleeping && source.isWaiting }
        return chain
    }

    /// Awake and silent at 600 s after one stored fix at 0 s.
    private func silentChain(
        holdTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { await $0() }
    ) async -> ChainRig {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 50)], [], [], []], holdsOpen: true)
        let chain = ChainRig(source, clockStart: Fix.time(600), holdTime: holdTime)
        chain.engine.start(launch: .user)
        await settle("first fix stored") { chain.lastRecordedAt == Fix.time(0) }
        return chain
    }

    // MARK: Finding 1: a draining engine with an inside candidate is possibly asleep

    @Test(arguments: [1000.0, 300.0])
    func anExitDuringASealedZoneEntryIsClassifiedAgainstTheCandidate(north: Double) async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 250)], []], holdsOpen: true)
        let chain = ChainRig(source, zones: [Zones.a], clockStart: Fix.time(60))
        chain.lastRecordedAt = Fix.time(0)  // a point stored under 120 s ago
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(10) } }
        chain.engine.start(launch: .user)
        await settle("zone-entry commit held") { chain.rig.sink.isHeld }
        #expect(chain.rig.probeList.contains(.sealed(1)))

        chain.exit(north: north)
        chain.rig.sink.release()
        if north > 400 {
            #expect(chain.watchdogEvents() == ["exit"], "a fresh outside fix is not suppressed by the recent point")
            await settle("replacement") { source.updatesCount == 2 }
            await drainTasks()
            #expect(!chain.engine.isZoneSleeping, "the drain reopens instead of sleeping on the older inside fix")
            #expect(chain.rig.waits == 0)
        } else {
            #expect(chain.watchdogEvents() == ["suppressed"], "the inside control")
            await settle("sleep") { chain.engine.isZoneSleeping }
        }
        chain.engine.stop()
    }

    // MARK: Finding 4: re-sleep evidence must postdate the confirmed exit

    @Test func aCachedInsideFixOlderThanTheConfirmedExitNeitherReSleepsNorExcusesTheAlert() async {
        let chain = await sleepingChain(after: 300, next: [
            [Fix.event(at: 310, north: 260)],  // the probe's replacement re-sleeps on a fix after the probe
            [Fix.event(at: 310, north: 260)],  // the promoted replacement gets the same cached fix again
            []
        ])
        chain.exit(north: nil)
        #expect(chain.watchdogEvents() == ["probe"])
        await settle("re-slept") { chain.engine.isZoneSleeping && chain.source.updatesCount == 2 }
        await settle("probe timer") { chain.clock.installed == 1 }
        chain.clock.advance(30)
        chain.exit(north: 1000)
        #expect(chain.watchdogEvents().suffix(2) == ["exit", "promoted"])
        await settle("promoted timer") { chain.clock.installed == 2 }
        await drainTasks()
        #expect(!chain.engine.isZoneSleeping, "the cached fix is older than evidence already seen")

        chain.clock.advance(30)  // the probe's own deadline: retired
        await drainTasks()
        chain.clock.advance(30)  // the promoted deadline
        await settle("expiry") { chain.watchdogEvents().contains("alert") || chain.watchdogEvents().contains("re_slept") }
        #expect(!chain.watchdogEvents().contains("re_slept"))
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 1)
        chain.engine.stop()
    }

    // MARK: Finding 5: a silent probe returns to the sleep it probed

    @Test func aSilentProbeReplacementReturnsToTheSleepItProbed() async {
        let chain = await sleepingChain(after: 300, next: [[], []])
        chain.exit(north: nil)
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await settle("probe timer") { chain.clock.installed == 1 }
        chain.clock.advance(61)
        await settle("expiry") { chain.watchdogEvents().contains("inconclusive") }
        await settle("asleep again") { chain.engine.isZoneSleeping && chain.source.isWaiting }
        #expect(chain.rig.waits == 2, "the zone wait is registered again")
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0)

        chain.source.exitZones()
        await settle("the restored wait wakes it") { chain.source.updatesCount == 3 }
        chain.engine.stop()
    }

    // MARK: Finding 6: only outside evidence against the probed zones promotes a probe

    @Test(arguments: [nil, 300.0] as [Double?])
    func aSecondExitStillInsideTheProbedZoneCannotPromoteTheProbe(north: Double?) async {
        let chain = await sleepingChain(after: 300, next: [[], [], []])
        chain.exit(north: nil)
        await settle("probe replacement") { chain.source.updatesCount == 2 }
        await settle("probe timer") { chain.clock.installed == 1 }
        chain.clock.advance(30)
        chain.exit(north: north)
        #expect(chain.watchdogEvents().last == "suppressed")
        #expect(!chain.watchdogEvents().contains("promoted"))
        chain.clock.advance(31)
        await settle("expiry") { chain.watchdogEvents().contains("inconclusive") || chain.watchdogEvents().contains("alert") }
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0)
        chain.engine.stop()
    }

    @Test func anOutsideExitAgainstTheProbedZoneStillPromotesTheProbe() async {
        let chain = await sleepingChain(after: 300, next: [[], [], []])
        chain.exit(north: nil)
        await settle("probe timer") { chain.clock.installed == 1 }
        chain.clock.advance(30)
        chain.exit(north: 1000)
        #expect(chain.watchdogEvents().suffix(2) == ["exit", "promoted"])
        chain.engine.stop()
    }

    // MARK: Finding 8: the background grant lasts until the alert is scheduled

    @Test func theBackgroundGrantLastsUntilTheAlertIsScheduled() async {
        let grantEnded = Flag()
        let chain = await silentChain(holdTime: { body in
            await body()
            grantEnded.set()
        })
        chain.centre.holdSchedules()
        chain.exit(north: 500)
        await settle("timer") { chain.clock.installed == 1 }
        chain.clock.advance(61)
        await settle("scheduling in flight") { chain.centre.isHeld }
        await drainTasks()
        #expect(!grantEnded.isSet, "the grant is still held while the centre call runs")
        chain.centre.release()
        await settle("grant ended") { grantEnded.isSet }
        #expect(chain.alerts == 1)
        chain.engine.stop()
    }

    // MARK: Finding 9: a queued alert cannot outlive its recording

    @Test func anAlertQueuedBehindAnotherOperationIsRetiredByAStop() async {
        let chain = await silentChain()
        chain.exit(north: 500)
        await settle("timer") { chain.clock.installed == 1 }
        let centre = chain.centre
        centre.holdSchedules()
        chain.dog.enqueueNotification {
            await centre.schedule(WatchdogNotification(
                identifier: WatchdogIdentifiers.locationAlert, reason: .locationOff, title: "", body: "", trigger: .immediate))
        }
        await settle("earlier operation in flight") { centre.isHeld }
        chain.clock.advance(61)
        await settle("alert decided") { chain.watchdogEvents().contains("alert") }
        chain.engine.stop()
        centre.release()
        await chain.dog.notificationsSettled()
        #expect(chain.alerts == 0, "the stopped recording's alert is not posted")
        #expect(!chain.episode.isStoppedEpisodeOpen(), "and its episode is closed, so a later failure alerts again")
    }

    // MARK: Finding 10: a retired recording's receipt does not count as recency

    @Test func aRetiredRecordingsReceiptLeavesTheWatchdogsRecencyAlone() async {
        let source = ScriptedLocationSource(
            segments: [[Fix.event(at: 500, north: 0), Fix.event(at: 510, north: 50)], []], holdsOpen: true)
        let chain = ChainRig(source, clockStart: Fix.time(600))
        chain.rig.sink.hold { $0.contains { $0.timestamp == Fix.time(510) } }
        chain.engine.start(launch: .user)
        await settle("A's commit held") { chain.rig.sink.isHeld }
        #expect(chain.lastRecordedAt == nil)
        chain.engine.stop()
        chain.engine.start(launch: .user)
        chain.rig.sink.release()
        // The retired recording's receipt has been handled, not merely stored.
        await settle("A's receipt handled") { chain.receiptTimes.contains(Fix.time(510)) }
        #expect(chain.lastRecordedAt == nil, "A's fixes are not B's recency")
        chain.exit(north: 500)
        #expect(chain.watchdogEvents() == ["restart"], "B's qualifying exit is not suppressed by A's fix")
        chain.engine.stop()
    }
}
