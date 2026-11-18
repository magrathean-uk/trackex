import CoreLocation
import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Fixes, zone sleep, the zone filter and the background refresh task.
extension WatchTracker {
    /// Every fix: zone transitions, and a point while tracking at full accuracy that passes `PointSpacing`;
    /// the kept point then passes `ZoneFilter` and is persisted before anything else happens to it. Only a
    /// kept point gets its own `fix` line; every fix counts towards the minute's `fix_summary`, which holds no
    /// position. The observed snapshot changes only on a zone transition, or once when the fix marks where the
    /// phone is, not on every fix.
    func received(_ fix: WatchFix) {
        let now = Date()
        // Before the motion check: a takeover it triggers must not make this dormant fix count as full.
        let takenUnder = location.demand
        if policy.mode == .a {
            if takenUnder == .dormant { askIfAway(fix, at: now) }
            checkDistance(fix, at: now)
        }
        lastFix = fix
        if snapshot.phonePosition == nil, !policy.isPhoneAbsent(at: now) {
            // The heartbeat arrived while the watch had no position: the phone is where this fix is.
            snapshot.phonePosition = MotionAnchor(fix)
            save()
        }
        var zoneSleep = snapshot.zoneSleep
        let wasInside = zoneSleep.current != nil
        let transition = zoneSleep.update(coordinate: fix.coordinate, accuracy: fix.horizontalAccuracy, zones: snapshot.zones)
        if transition != nil { snapshot.zoneSleep = zoneSleep }
        var kept = false
        if takenUnder == .full, policy.state == .full, !Self.isEnter(transition) {
            let point = fix.point()
            kept = spacing.accept(point)
            if kept {
                dispatch(.keptPoint, at: now)
                enqueue { tracker in await tracker.buffer([point]) }
            }
        }
        if kept {
            record(.fix, [
                "ts": .int(fix.epochMilliseconds), "lat": .double(fix.latitude), "lon": .double(fix.longitude),
                "speed": .double(fix.speed), "accuracy": .double(fix.horizontalAccuracy), "source": .string(fix.source),
                "kept": .bool(true), "full_accuracy": .bool(true), "demand": .string(takenUnder.name)
            ])
        }
        let sample = FixSummary.Sample(
            accuracy: fix.horizontalAccuracy, fromPhone: fix.fromAccessory, fullAccuracy: takenUnder == .full, kept: kept,
            insideZone: wasInside)
        noteFix(sample, demand: takenUnder.name, at: now)
        if let transition { apply(transition) }
    }

    /// A: every dormant fix goes to the policy, which asks the phone again when the fix lies far from where the
    /// phone was last heard or answered from, even while the heartbeat is fresh (an answer or a heartbeat over
    /// Wi-Fi or Apple's relay does not show the phone is near).
    private func askIfAway(_ fix: WatchFix, at now: Date) {
        let before = policy.activePing
        dispatch(.position(fix.presenceFix), at: now, reason: "moved_from_phone")
        if policy.activePing != before, policy.isTakeoverPending {
            record(.session, ["event": .string("moving"), "signal": .string("distance_from_phone")])
        }
    }

    /// A: the distance signal while the phone is absent. The anchor is where the phone was last heard (set by
    /// each fresh heartbeat and near answer, or by the first fix). A fix of 65 m or better more than 150 m from
    /// it counts as moving, and the fix becomes the new anchor, so a watch that stays put stops counting as
    /// moving.
    private func checkDistance(_ fix: WatchFix, at now: Date) {
        guard let anchor = snapshot.motionAnchor else {
            snapshot.motionAnchor = MotionAnchor(fix)
            save()
            return
        }
        guard policy.isPhoneAbsent(at: now), fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= WatchTrackingPolicy.usableAccuracy else { return }
        let origin = CLLocation(latitude: anchor.latitude, longitude: anchor.longitude)
        let current = CLLocation(latitude: fix.latitude, longitude: fix.longitude)
        guard current.distance(from: origin) > WatchTrackingPolicy.awayMetres else { return }
        snapshot.motionAnchor = MotionAnchor(fix)
        save()
        moving(signal: "distance")
    }

    /// The watch's position now: the latest fix while a location session runs (a still watch gets no new fixes
    /// under the distance filter), otherwise only a fix from the last two minutes.
    func currentFix(at now: Date) -> WatchFix? {
        guard let lastFix else { return nil }
        if location.demand != .none { return lastFix }
        return abs(now.timeIntervalSince(lastFix.timestamp)) <= 120 ? lastFix : nil
    }

    /// Counts a fix towards the summary; a summary holds one demand and about a minute.
    private func noteFix(_ sample: FixSummary.Sample, demand: String, at now: Date) {
        if !fixSummary.isEmpty, fixSummary.demand != demand { flushFixSummary(at: now) }
        fixSummary.add(sample, demand: demand, at: now)
        if fixSummary.isDue(at: now) { flushFixSummary(at: now) }
    }

    func flushFixSummary(at now: Date) {
        guard !fixSummary.isEmpty else { return }
        record(.session, fixSummary.fields(at: now))
        fixSummary = FixSummary()
    }

    private static func isEnter(_ transition: ZoneSleepTracker.Transition?) -> Bool {
        if case .enter = transition { return true }
        return false
    }

    /// Offers raw points to `ZoneFilter` and persists what it releases.
    func buffer(_ raw: [Point]) async {
        await persist(.points(raw))
    }

    /// End of a tracking stretch: the filter releases its held point into the queue.
    func finishStretch() async {
        await persist(.finish)
    }

    /// Replays every unpersisted input, then `input`, through `ZoneFilter` from the saved filter state, appends
    /// what it releases to the persistent queue and only then saves the new filter state. When the queue cannot
    /// be opened or written, the inputs stay in `unpersisted` and the saved state is not advanced, so the next
    /// point, stretch end or flush replays them; nothing is dropped.
    func persist(_ input: FilterInput?) async {
        if let input { unpersisted.append(input) }
        guard !unpersisted.isEmpty else { return }
        guard let queue = openedQueue() else {
            notPersisted(error: "queue_unavailable")
            return
        }
        var state = snapshot.filterState.state
        let released = unpersisted.replay(through: filter, zones: snapshot.zones.circles, state: &state)
        do {
            try await queue.append(released)
        } catch {
            notPersisted(error: "\(error)")
            return
        }
        if persistFailing {
            record(.session, ["event": .string("points_persisted_after_retry"), "inputs": .int(unpersisted.count)])
        }
        unpersisted.removeAll()
        persistFailing = false
        snapshot.filterState = StoredFilterState(state)
        save()
        pendingPoints = await queue.pendingPointCount
        unacknowledgedPoints = await queue.unacknowledgedPointCount
        if pendingPoints >= Self.sealThreshold { await flush(reason: "threshold") }
    }

    /// A tick writes again the inputs a failed write left behind, so they do not wait for the next point or
    /// flush (a heartbeat may have ended the stretch while writes failed). Once written, a stretch that is over
    /// is sealed and sent.
    func retryUnpersisted() {
        guard !unpersisted.isEmpty, !persistRetryQueued else { return }
        persistRetryQueued = true
        enqueue { tracker in
            tracker.persistRetryQueued = false
            await tracker.persist(nil)
            if tracker.unpersisted.isEmpty, !tracker.policy.isTracking { await tracker.flush(reason: "retry") }
        }
    }

    /// Logs the first failure of an outage; later ones only grow `unpersisted`.
    private func notPersisted(error: String) {
        if !persistFailing {
            record(.alert, [
                "type": .string("point_not_persisted"), "error": .string(error), "inputs_kept": .int(unpersisted.count)
            ])
        }
        persistFailing = true
    }

    /// Records a change of location permission, which the screens show.
    func locationAccessChanged() {
        let access = location.access
        guard access != locationAccess else { return }
        locationAccess = access
        record(.session, [
            "event": .string("location_access"), "status": .string(access.status),
            "reduced_accuracy": .bool(access.reducedAccuracy)
        ])
    }

    /// Logs the `zone` line and tells the policy, which stops full-accuracy updates inside and resumes them
    /// on leaving.
    func apply(_ transition: ZoneSleepTracker.Transition) {
        let entering: Bool
        let circle: ZoneCircle
        switch transition {
        case let .enter(zone): (entering, circle) = (true, zone)
        case let .exit(zone): (entering, circle) = (false, zone)
        }
        let name = entering ? "enter" : "exit"
        record(.zone, [
            "transition": .string(name), "lat": .double(circle.centre.latitude), "lon": .double(circle.centre.longitude),
            "radius_m": .double(circle.radiusMetres), "test_zone": .bool(circle == snapshot.testZone)
        ])
        dispatch(entering ? .enteredZone : .leftZone, reason: "zone_\(name)")
    }

    /// The zone set changed (phone context or test zone): leave a zone that no longer exists.
    func zonesChanged() {
        if let transition = snapshot.zoneSleep.zonesChanged(snapshot.zones) { apply(transition) }
        save()
    }

    // MARK: Test zone (kept until M04-T05)

    /// Sets the test zone around the latest fix, or one taken now.
    func setTestZoneHere() async {
        var fix = lastFix
        if fix == nil || Date().timeIntervalSince(fix?.timestamp ?? .distantPast) > 60 {
            fix = await WatchLocation.oneFix(timeout: .seconds(20))
        }
        guard let fix else {
            record(.zone, ["transition": .string("test_zone_failed"), "reason": .string("no_fix")])
            return
        }
        let circle = ZoneCircle(centre: fix.coordinate, radiusMetres: snapshot.testZoneRadius)
        snapshot.testZone = circle
        record(.zone, [
            "transition": .string("test_zone_set"), "lat": .double(circle.centre.latitude),
            "lon": .double(circle.centre.longitude), "radius_m": .double(circle.radiusMetres)
        ])
        zonesChanged()
    }

    func clearTestZone() {
        snapshot.testZone = nil
        record(.zone, ["transition": .string("test_zone_cleared")])
        zonesChanged()
    }

    // MARK: Background refresh

    /// One background refresh: re-evaluates the heartbeat, takes one fix and schedules the next refresh.
    func handleRefresh(_ task: WKApplicationRefreshBackgroundTask) {
        start()
        dispatch(.tick)
        Task {
            let fix = await WatchLocation.oneFix(timeout: .seconds(10))
            record(.wake, ["task": .string("refresh"), "fix_obtained": .bool(fix != nil), "watch_state": .string(policy.state.rawValue)])
            if let fix { received(fix) }
            scheduleRefresh()
            task.setTaskCompletedWithSnapshot(false)
        }
    }
}
