import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Fixes, zone sleep and the background refresh task.
extension PilotController {
    /// Every fix: zone transitions, a kept point while tracking at full accuracy, and one `fix` line with its
    /// accuracy and source.
    func received(_ fix: WatchFix) {
        let takenUnder = location.demand
        lastFix = fix
        if !policy.isPhoneAbsent(at: fix.timestamp), fix.horizontalAccuracy >= 0 { snapshot.lastPresentFix = fix }
        let transition = snapshot.zone.update(coordinate: fix.coordinate, accuracy: fix.horizontalAccuracy, zones: snapshot.zones)
        var keep = false
        if takenUnder == .full, policy.state == .full, !isEnter(transition) { keep = spacing.accept(fix.point()) }
        if keep {
            Task { await persist(fix, takenUnder: takenUnder) }
        } else {
            recordFix(fix, takenUnder: takenUnder, kept: false, error: nil)
        }
        if let transition { apply(transition) }
    }

    private func isEnter(_ transition: ZoneSleepTracker.Transition?) -> Bool {
        if case .enter = transition { return true }
        return false
    }

    /// The point is persisted before its line says `kept`, so a kept point is always on disk for hand-over.
    private func persist(_ fix: WatchFix, takenUnder: WatchTrackingPolicy.LocationDemand) async {
        guard let queue else {
            recordFix(fix, takenUnder: takenUnder, kept: false, error: "queue_unavailable")
            return
        }
        do {
            try await queue.append([fix.point()])
            recordFix(fix, takenUnder: takenUnder, kept: true, error: nil)
            pendingPoints = await queue.pendingPointCount
            if pendingPoints >= Self.sealThreshold { await flush(reason: "threshold") }
        } catch {
            recordFix(fix, takenUnder: takenUnder, kept: false, error: "\(error)")
        }
    }

    func recordFix(_ fix: WatchFix, takenUnder: WatchTrackingPolicy.LocationDemand, kept: Bool, error: String?) {
        var fields: [String: DiagnosticsValue] = [
            "ts": .int(fix.epochMilliseconds), "lat": .double(fix.latitude), "lon": .double(fix.longitude),
            "speed": .double(fix.speed), "accuracy": .double(fix.horizontalAccuracy), "source": .string(fix.source),
            "kept": .bool(kept), "full_accuracy": .bool(takenUnder == .full), "demand": .string(takenUnder.name),
            "simulated": .bool(fix.simulated)
        ]
        if let error { fields["error"] = .string(error) }
        record(.fix, fields)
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
        let event: WatchTrackingPolicy.Event = entering ? .enteredZone : .leftZone
        record(.zone, [
            "transition": .string(name), "lat": .double(circle.centre.latitude), "lon": .double(circle.centre.longitude),
            "radius_m": .double(circle.radiusMetres), "test_zone": .bool(circle == snapshot.testZone)
        ])
        dispatch(event, reason: "zone_\(name)")
    }

    /// The zone set changed (phone context or test zone): leave a zone that no longer exists.
    func zonesChanged() {
        if let transition = snapshot.zone.zonesChanged(snapshot.zones) { apply(transition) }
        save()
    }

    // MARK: Test zone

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

    /// One background refresh: re-evaluates the heartbeat, attempts one fix and logs the outcome
    /// (question 3), then schedules the next refresh.
    func handleRefresh(_ task: WKApplicationRefreshBackgroundTask) {
        start()
        dispatch(.tick)
        let began = Date()
        Task {
            let fix = await WatchLocation.oneFix(timeout: .seconds(10))
            var fields: [String: DiagnosticsValue] = [
                "task": .string("refresh"), "fix_obtained": .bool(fix != nil),
                "waited_ms": .int(Int(Date().timeIntervalSince(began) * 1000)), "app_state": .string(appStateName),
                "watch_state": .string(policy.state.rawValue)
            ]
            if let fix {
                fields["accuracy"] = .double(fix.horizontalAccuracy)
                fields["source"] = .string(fix.source)
                fields["fix_age_s"] = .double(Date().timeIntervalSince(fix.timestamp))
            }
            record(.wake, fields)
            if let fix { received(fix) }
            scheduleRefresh()
            task.setTaskCompletedWithSnapshot(false)
        }
    }
}
