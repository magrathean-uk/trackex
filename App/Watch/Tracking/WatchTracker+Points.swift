import CoreLocation
import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Fixes, zone sleep, the zone filter and the background refresh task.
extension WatchTracker {
    /// Every fix: zone transitions, and a point while tracking at full accuracy that passes `PointSpacing`;
    /// the kept point then passes `ZoneFilter` and is persisted before anything else happens to it.
    func received(_ fix: WatchFix) {
        let now = Date()
        // Before the motion check: a takeover it triggers must not make this dormant fix count as full.
        let takenUnder = location.demand
        if policy.mode == .a {
            if !policy.isPhoneAbsent(at: now) || snapshot.motionAnchor == nil {
                snapshot.motionAnchor = MotionAnchor(latitude: fix.latitude, longitude: fix.longitude)
                save()
            } else if fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 65, let anchor = snapshot.motionAnchor {
                let origin = CLLocation(latitude: anchor.latitude, longitude: anchor.longitude)
                let current = CLLocation(latitude: fix.latitude, longitude: fix.longitude)
                if current.distance(from: origin) > 150 {
                    // Re-anchored here, so a watch that stays put stops counting as moving.
                    snapshot.motionAnchor = MotionAnchor(latitude: fix.latitude, longitude: fix.longitude)
                    save()
                    moving(signal: "distance")
                }
            }
        }
        lastFix = fix
        let transition = snapshot.zoneSleep.update(
            coordinate: fix.coordinate, accuracy: fix.horizontalAccuracy, zones: snapshot.zones)
        var kept = false
        if takenUnder == .full, policy.state == .full, !Self.isEnter(transition) {
            let point = fix.point()
            kept = spacing.accept(point)
            if kept {
                dispatch(.keptPoint, at: now)
                enqueue { tracker in await tracker.buffer([point]) }
            }
        }
        record(.fix, [
            "ts": .int(fix.epochMilliseconds), "lat": .double(fix.latitude), "lon": .double(fix.longitude),
            "speed": .double(fix.speed), "accuracy": .double(fix.horizontalAccuracy), "source": .string(fix.source),
            "kept": .bool(kept), "full_accuracy": .bool(takenUnder == .full), "demand": .string(takenUnder.name)
        ])
        if let transition { apply(transition) }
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
        if pendingPoints >= Self.sealThreshold { await flush(reason: "threshold") }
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
