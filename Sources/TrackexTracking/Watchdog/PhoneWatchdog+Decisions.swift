import Foundation
import TrackexCore

/// The watchdog's exit, expiry and alert decisions (N22), each taken in one main-actor turn.
extension PhoneWatchdog {
    func sleepingExit(_ event: WatchdogRegionExit, state: WatchdogEngineState, now: Date) {
        let evidence = Self.classify(event.fix, against: state.sleepingCircles, now: now)
        switch evidence {
        case .outside:
            // Wake first: neither the last point's age nor the episode can hold back an outside exit.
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
            if outcome.initiatedReopen { begin(event, confirmed: false, now: now) }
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
            // A probe is running and the phone left another circle: that is evidence of movement.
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
        if opened, !current.extended {
            current.extended = true
            current.generation = engineState().generation
            current.token = installTimer()
        }
        recovery = current
    }

    func begin(_ event: WatchdogRegionExit, confirmed: Bool, now: Date) {
        let token = installTimer()
        recovery = Recovery(
            token: token, confirmed: confirmed, startedAt: now, generation: engineState().generation,
            circle: event.circle)
    }

    /// Starts a grace timer and retires the previous one. iOS may suspend the app during the wait, which
    /// would stop the alert posting; `holdTime` keeps a background task open until the wait is over (the
    /// app passes `BackgroundTimeGrant`).
    func installTimer() -> Int {
        timers += 1
        let token = timers
        timerTask?.cancel()
        let wait = wait, holdTime = holdTime
        timerTask = Task {
            await holdTime {
                do { try await wait(.seconds(Self.graceSeconds)) } catch { return }
                guard !Task.isCancelled else { return }
                await self.expire(token)
            }
        }
        return token
    }

    func endRecovery() {
        recovery = nil
        timerTask?.cancel()
        timerTask = nil
    }

    /// The grace period ran out: one turn reads the recovery, the engine and the last point.
    func expire(_ token: Int) {
        guard let current = recovery, current.token == token else { return }
        recovery = nil
        timerTask = nil
        let state = engineState()
        if state.stopped || state.generation != current.generation {
            record("abandoned", [:])
            return
        }
        if !current.confirmed {
            record("inconclusive", [:])
            return
        }
        if state.phase == .sleeping, let evidence = state.sleepEvidence, evidence > current.startedAt {
            record("re_slept", [:])
            return
        }
        if let last = [recentPoint(), lastPoint?.timestamp].compactMap({ $0 }).max(), last > current.startedAt {
            return
        }
        guard !episode.isStoppedEpisodeOpen() else { return }
        episode.setStoppedEpisodeOpen(true)
        episodeToken += 1
        let owner = episodeToken
        record("alert", ["reason": .string(WatchdogReason.notRunningWhileMoving.rawValue)])
        let centre = centre
        enqueueNotification { [weak self] in
            guard let self, self.episodeToken == owner, self.episode.isStoppedEpisodeOpen() else { return }
            await centre.schedule(WatchdogNotification(
                identifier: WatchdogIdentifiers.stoppedAlert, reason: .notRunningWhileMoving,
                title: "Tracking has stopped", body: "You are on the move but trackex is not recording. Tap to resume.",
                trigger: .immediate))
        }
    }

    /// Runs alert scheduling and removal one after another, in the order they were decided.
    func enqueueNotification(_ operation: @escaping @MainActor () async -> Void) {
        let previous = notifications
        notifications = Task {
            await previous?.value
            await operation()
        }
    }

    static func classify(_ fix: WatchdogFix?, against circles: [ZoneCircle], now: Date) -> WatchdogExitEvidence {
        guard let fix, fix.horizontalAccuracy >= 0, abs(now.timeIntervalSince(fix.timestamp)) <= freshSeconds,
              let edge = ZoneSet(circles: circles).distanceToEdge(fix.coordinate) else { return .unknown }
        if edge > fix.horizontalAccuracy { return .outside }
        if -edge >= fix.horizontalAccuracy { return .inside }
        return .unknown
    }
}
