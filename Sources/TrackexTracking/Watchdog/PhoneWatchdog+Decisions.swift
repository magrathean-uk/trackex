import Foundation
import TrackexCore

/// The watchdog's exit, expiry and alert decisions (N22), each taken in one main-actor turn.
extension PhoneWatchdog {
    func sleepingExit(_ event: WatchdogRegionExit, state: WatchdogEngineState, now: Date) {
        let evidence = Self.classify(event.fix, against: state.sleepingCircles, now: now)
        switch evidence {
        case .outside:
            // Wake first: neither the last point's age nor the episode can hold back an outside exit.
            if let fix = event.fix { noteOutside(fix.timestamp) }
            let outcome = restart(.watchdog)
            record("exit", ["classification": .string(evidence.rawValue), "action": .string("\(outcome)")])
            confirm(event, opened: outcome.initiatedReopen, now: now)
        case .inside:
            record("suppressed", ["classification": .string(evidence.rawValue)])
            recenter(event.freshCoordinate(now: now) ?? lastPoint?.coordinate ?? event.circle.centre)
        case .unknown:
            guard recovery == nil, !episode.isStoppedEpisodeOpen() else {
                record("suppressed", [
                    "classification": .string(evidence.rawValue),
                    "reason": .string(recovery == nil ? "episode_open" : "recovering")
                ])
                return
            }
            let outcome = restart(.watchdogProbe)
            record("probe", ["classification": .string(evidence.rawValue), "action": .string("\(outcome)")])
            if outcome.initiatedReopen { begin(event, confirmed: false, now: now, probing: state.sleepingCircles) }
        }
    }

    func awakeExit(_ event: WatchdogRegionExit, now: Date) {
        let recordedAt = [recentPoint(), lastPoint?.timestamp].compactMap { $0 }.max()
        let age = recordedAt.map { max(0, now.timeIntervalSince($0)) }
        if let age, age <= Self.freshSeconds {
            record("suppressed", ["seconds_since_last_point": .double(age)])
            recenter(event.freshCoordinate(now: now) ?? lastPoint?.coordinate ?? event.circle.centre)
            return
        }
        let ageField = age.map(DiagnosticsValue.double) ?? .string("unknown")
        if episode.isStoppedEpisodeOpen() {
            // The alert is out: retry recording, without another timer or alert.
            let outcome = restart(.watchdog)
            record("retry", ["seconds_since_last_point": ageField, "action": .string("\(outcome)")])
            return
        }
        if let current = recovery {
            if current.confirmed {
                record("suppressed", ["seconds_since_last_point": ageField, "reason": .string("recovering")])
                return
            }
            // A probe is running: only a fix confidently outside the zones it probed is evidence of movement.
            let evidence = Self.classify(event.fix, against: current.probeCircles, now: now)
            guard evidence == .outside, let fix = event.fix else {
                record("suppressed", ["classification": .string(evidence.rawValue), "reason": .string("probing")])
                return
            }
            noteOutside(fix.timestamp)
            let outcome = restart(.watchdog)
            record("exit", ["seconds_since_last_point": ageField, "action": .string("\(outcome)")])
            confirm(event, opened: outcome.initiatedReopen, now: now)
            return
        }
        let outcome = restart(.watchdog)
        record("restart", ["seconds_since_last_point": ageField, "action": .string("\(outcome)")])
        guard outcome != .blocked else { return }
        begin(event, confirmed: true, now: now)
    }

    /// Outside evidence: promotes a probe (or keeps a confirmed recovery) and gives a reopen it caused one
    /// fresh grace period; without a recovery, starts a confirmed one unless the alert is already out.
    func confirm(_ event: WatchdogRegionExit, opened: Bool, now: Date) {
        guard var current = recovery else {
            if opened, !episode.isStoppedEpisodeOpen() { begin(event, confirmed: true, now: now) }
            return
        }
        if !current.confirmed {
            current.confirmed = true
            record("promoted", [:])
        }
        current.baseline = now
        if opened, !current.extended {
            current.extended = true
            current.generation = engineState().generation
            current.token = installTimer()
        }
        recovery = current
    }

    func begin(_ event: WatchdogRegionExit, confirmed: Bool, now: Date, probing circles: [ZoneCircle] = []) {
        let token = installTimer()
        recovery = Recovery(
            token: token, confirmed: confirmed, startedAt: now, baseline: now, generation: engineState().generation,
            circle: event.circle, probeCircles: circles)
    }

    /// Starts a grace timer and retires the previous one. iOS may suspend the app during the wait, which
    /// would stop the alert posting; `holdTime` keeps a background task open until the wait is over and
    /// any alert it decided has reached the notification centre (the app passes `BackgroundTimeGrant`).
    func installTimer() -> Int {
        timers += 1
        let token = timers
        timerTask?.cancel()
        let wait = wait, holdTime = holdTime
        timerTask = Task {
            await holdTime {
                do { try await wait(.seconds(Self.graceSeconds)) } catch { return }
                guard !Task.isCancelled else { return }
                let alert = await self.expire(token)
                await alert?.value
            }
        }
        return token
    }

    func endRecovery() {
        recovery = nil
        timerTask?.cancel()
        timerTask = nil
    }

    /// The grace period ran out: one turn reads the recovery, the engine and the last point. Returns the
    /// queued alert scheduling, if it decided one.
    @discardableResult
    func expire(_ token: Int) -> Task<Void, Never>? {
        guard let current = recovery, current.token == token else { return nil }
        recovery = nil
        timerTask = nil
        let state = engineState()
        if state.stopped || state.generation != current.generation {
            record("abandoned", [:])
            return nil
        }
        if !current.confirmed {
            record("inconclusive", [:])
            // The probe found nothing: the engine returns to the sleep it probed, if nothing newer arrived.
            restoreSleep()
            return nil
        }
        if state.isPossiblyAsleep, let evidence = state.sleepEvidence, evidence > current.baseline {
            record("re_slept", [:])
            return nil
        }
        if let last = [recentPoint(), lastPoint?.timestamp].compactMap({ $0 }).max(), last > current.startedAt {
            return nil
        }
        guard !episode.isStoppedEpisodeOpen() else { return nil }
        episode.setStoppedEpisodeOpen(true)
        episodeToken += 1
        let owner = episodeToken, generation = current.generation
        record("alert", ["reason": .string(WatchdogReason.notRunningWhileMoving.rawValue)])
        let centre = centre
        return enqueueNotification { [weak self] in
            guard let self, self.episodeToken == owner, self.episode.isStoppedEpisodeOpen() else { return }
            let now = self.engineState()
            guard !now.stopped, now.generation == generation else {
                // The recording that failed is gone: retire its episode too, so a later failure alerts again.
                self.episode.setStoppedEpisodeOpen(false)
                self.episodeToken += 1
                self.record("alert_retired", [:])
                return
            }
            await centre.schedule(WatchdogNotification(
                identifier: WatchdogIdentifiers.stoppedAlert, reason: .notRunningWhileMoving,
                title: "Tracking has stopped", body: "You are on the move but trackex is not recording. Tap to resume.",
                trigger: .immediate))
        }
    }

    /// Runs alert scheduling and removal one after another, in the order they were decided.
    @discardableResult
    func enqueueNotification(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = notifications
        let task = Task {
            await previous?.value
            await operation()
        }
        notifications = task
        return task
    }

    static func classify(_ fix: WatchdogFix?, against circles: [ZoneCircle], now: Date) -> WatchdogExitEvidence {
        guard let fix, fix.horizontalAccuracy >= 0, abs(now.timeIntervalSince(fix.timestamp)) <= freshSeconds,
              let edge = ZoneSet(circles: circles).distanceToEdge(fix.coordinate) else { return .unknown }
        if edge > fix.horizontalAccuracy { return .outside }
        if -edge >= fix.horizontalAccuracy { return .inside }
        return .unknown
    }
}
