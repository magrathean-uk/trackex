import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)
private let metresPerDegree = Contract.earthRadiusMetres * Double.pi / 180
private let zone = ZoneCircle(centre: Coordinate(latitude: 50, longitude: 10), radiusMetres: 100)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A fix `north` metres north of the zone centre.
private func fix(_ seconds: TimeInterval, north: Double, accuracy: Double = 10) -> Point {
    Point(timestamp: at(seconds), utcOffsetMinutes: 0, latitude: 50 + north / metresPerDegree, longitude: 10,
          altitude: nil, horizontalAccuracy: accuracy, speed: 10, course: 0, source: .watch)
}

/// One fix through `FixAdmission.decide`, the order `WatchTracker.received` uses (issue 47): the transition a held
/// exit makes reaches the policy first, then the point decision and spacing, then any other transition. Kept points
/// go through `ZoneFilter` as the watch persists them.
private final class Run {
    var policy = WatchTrackingPolicy(staleAfter: 180)
    var spacing = PointSpacing()
    var kept: [Date] = []
    var keptPoints: [Point] = []

    func receive(_ point: Point, takenUnder: WatchTrackingPolicy.LocationDemand,
                 _ transition: ZoneSleepTracker.Transition?) {
        let now = point.timestamp
        let decision = FixAdmission.decide(
            transition, takenUnder: takenUnder, accuracy: point.horizontalAccuracy,
            policy: { self.policy }, at: now, apply: { self.apply($0, at: now) })
        if decision.admitted, FixAdmission.keep(point, exitTakeover: decision.exitTakeover, spacing: &spacing) != nil {
            kept.append(now)
            keptPoints.append(point)
        }
        if let later = decision.later { apply(later, at: now) }
    }

    func apply(_ transition: ZoneSleepTracker.Transition, at now: Date) {
        switch transition {
        case .enter: _ = policy.handle(.enteredZone, at: now)
        case .exit: _ = policy.handle(.leftZone, at: now)
        }
    }

    /// What the queue receives: the kept points through `ZoneFilter`, then the end of the stretch.
    func persisted(zones: [ZoneCircle]) -> [Point] {
        var state = ZoneFilterState()
        let filter = ZoneFilter()
        return filter.filterLater(keptPoints, zones: zones, state: &state) + filter.finish(zones: zones, state: &state)
    }
}

@Suite struct FixAdmissionTests {
    /// A coarse fix outside the zone says little about where the watch is: it leaves the zone only when it lies
    /// outside by more than the margin and its own accuracy.
    @Test func aCoarseFixDoesNotEndTheZoneRest() {
        let zones = ZoneSet(circles: [zone])
        var rest = ZoneSleepTracker()
        func update(gap: Double, accuracy: Double) -> ZoneSleepTracker.Transition? {
            let point = fix(0, north: zone.radiusMetres + gap)
            return rest.update(coordinate: point.coordinate, accuracy: accuracy, zones: zones)
        }
        #expect(update(gap: -100, accuracy: 10) == .enter(zone))
        #expect(update(gap: 150, accuracy: 300) == nil)
        #expect(update(gap: 25, accuracy: 10) == nil)
        #expect(rest.current == zone)
        #expect(update(gap: 35, accuracy: 10) == .exit(zone))
        // The accuracy the resting watch asks for still ends the rest well within 300 m of the zone's edge.
        #expect(update(gap: -100, accuracy: 10) == .enter(zone))
        #expect(update(gap: 125, accuracy: 100) == .exit(zone))
        // Far away, even a coarse fix is clear.
        #expect(update(gap: -100, accuracy: 10) == .enter(zone))
        #expect(update(gap: 350, accuracy: 300) == .exit(zone))
    }

    /// Review of round 2: ping at 0 s, the wait runs out inside the zone at 30 s, a 10 m-accuracy exit fix (taken
    /// under the dormant demand) at 60 s, the next callback back inside at 82 s, then a heartbeat. The outing keeps
    /// the exit fix, and after the wearer leaves again, the fixes outside.
    @Test func theExitFixOfAHeldTakeoverStartsTheOuting() throws {
        let run = Run()
        _ = run.policy.handle(.launched(bootID: "boot-1"), at: at(-300))
        _ = run.policy.handle(.heartbeat, at: at(-300))
        _ = run.policy.handle(.arm, at: at(-300))
        _ = run.policy.handle(.enteredZone, at: at(-290))
        _ = run.policy.handle(.tick, at: at(-1))
        _ = run.policy.handle(.moving, at: at(0))
        #expect(run.policy.isTakeoverPending)
        _ = run.policy.handle(.presenceTimeout, at: at(30))
        #expect(run.policy.heldInZoneSince == at(30))

        run.receive(fix(60, north: 150), takenUnder: .dormant, .exit(zone))
        #expect(run.policy.state == .full)
        run.receive(fix(82, north: 20), takenUnder: .full, .enter(zone))
        #expect(run.policy.state == .zoneSleep)
        _ = run.policy.handle(.heartbeat, at: at(90))
        #expect(run.policy.state == .zoneSleep)
        run.receive(fix(100, north: 150), takenUnder: .sleeping, .exit(zone))
        run.receive(fix(105, north: 200), takenUnder: .full, nil)
        run.receive(fix(110, north: 250), takenUnder: .full, nil)
        #expect(run.kept == [at(60), at(105), at(110)])
        let stored = run.persisted(zones: [zone])
        #expect(stored.first?.timestamp == at(60), "the exit fix is the outing's first stored point")
        // In and out on the same side: the line outside does not cross the zone, so it is joined.
        #expect(stored.map(\.breakBefore) == [false, false, false])
    }

    /// The fixes in the zone are gone in both cases. Only a line that would run through the zone is broken.
    @Test func aPauseInAZoneBreaksTheLineOnlyWhereItWouldCrossTheZone() {
        let run = Run()
        run.keptPoints = [fix(0, north: 150), fix(60, north: -150)]
        let through = run.persisted(zones: [zone])
        #expect(through.contains { $0.breakBefore })
        run.keptPoints = [fix(0, north: 150), fix(60, north: 160)]
        #expect(!run.persisted(zones: [zone]).contains { $0.breakBefore })
    }

    /// The exit fix arrives after the presence deadline (30 s) but before its timer callback has run: the policy is
    /// still dormant with the wait pending. The fix is still the outing's first point, not decided against a dormant
    /// policy and dropped.
    @Test func anExitFixAfterTheDeadlineButBeforeTheTimerStartsTheOuting() throws {
        let run = Run()
        _ = run.policy.handle(.launched(bootID: "boot-1"), at: at(-300))
        _ = run.policy.handle(.heartbeat, at: at(-300))
        _ = run.policy.handle(.arm, at: at(-300))
        _ = run.policy.handle(.enteredZone, at: at(-290))
        _ = run.policy.handle(.tick, at: at(-1))
        _ = run.policy.handle(.moving, at: at(0))
        #expect(run.policy.isTakeoverPending && run.policy.heldInZoneSince == nil)

        run.receive(fix(31, north: 150), takenUnder: .dormant, .exit(zone))
        #expect(run.policy.state == .full)
        #expect(run.kept == [at(31)], "the exit fix is the outing's first point")
    }

    /// Review of round 3: the same timeline with a 60 m-accuracy exit fix. Admission takes up to 65 m and spacing
    /// would drop anything over 50 m, but the exit fix is the outing's anchor, so it is kept.
    @Test func aCoarseExitFixOfAHeldTakeoverIsStillTheAnchor() throws {
        let run = Run()
        _ = run.policy.handle(.launched(bootID: "boot-1"), at: at(-300))
        _ = run.policy.handle(.heartbeat, at: at(-300))
        _ = run.policy.handle(.arm, at: at(-300))
        _ = run.policy.handle(.enteredZone, at: at(-290))
        _ = run.policy.handle(.tick, at: at(-1))
        _ = run.policy.handle(.moving, at: at(0))
        _ = run.policy.handle(.presenceTimeout, at: at(30))
        run.receive(fix(60, north: 150, accuracy: 60), takenUnder: .dormant, .exit(zone))
        #expect(run.policy.state == .full && run.kept == [at(60)])
        run.receive(fix(82, north: 20), takenUnder: .full, .enter(zone))
        #expect(run.kept == [at(60)])
    }

    /// The exit fix was taken under the dormant demand: only a usable accuracy makes it a point. An ordinary exit
    /// from zone sleep is not a takeover and goes to the policy after the point decision.
    @Test func onlyAUsableExitFixOfAHeldTakeoverIsAdmitted() {
        var policy = WatchTrackingPolicy(staleAfter: 180)
        _ = policy.handle(.launched(bootID: "boot-1"), at: at(-300))
        _ = policy.handle(.heartbeat, at: at(-300))
        _ = policy.handle(.arm, at: at(-300))
        #expect(!FixAdmission.appliesFirst(.exit(zone), policy: policy, at: at(60)))
        _ = policy.handle(.enteredZone, at: at(-290))
        _ = policy.handle(.tick, at: at(-1))
        _ = policy.handle(.moving, at: at(0))
        _ = policy.handle(.presenceTimeout, at: at(30))
        #expect(FixAdmission.appliesFirst(.exit(zone), policy: policy, at: at(60)))
        #expect(!FixAdmission.appliesFirst(.enter(zone), policy: policy, at: at(60)))
        #expect(!FixAdmission.appliesFirst(nil, policy: policy, at: at(60)))
        _ = policy.handle(.leftZone, at: at(60))
        for (accuracy, admitted) in [(10.0, true), (WatchTrackingPolicy.usableAccuracy, true), (80, false), (-1, false)] {
            #expect(FixAdmission.admits(takenUnder: .dormant, exitTakeover: true, policy: policy, transition: .exit(zone),
                                        accuracy: accuracy) == admitted)
        }
        #expect(!FixAdmission.admits(takenUnder: .dormant, exitTakeover: false, policy: policy, transition: nil, accuracy: 10))
        #expect(FixAdmission.admits(takenUnder: .full, exitTakeover: false, policy: policy, transition: nil, accuracy: 80))
        #expect(!FixAdmission.admits(takenUnder: .full, exitTakeover: false, policy: policy, transition: .enter(zone), accuracy: 5))
    }
}
