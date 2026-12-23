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
        case .unknown:
            guard recovery == nil, !episodeOpen(for: state.generation) else {
                record("suppressed", [
                    "classification": .string(evidence.rawValue),
                    "reason": .string(recovery == nil ? "episode_open" : "recovering")
                ])
                return
            }
            let outcome = restart(.watchdogProbe)
            record("probe", ["classification": .string(evidence.rawValue), "action": .string("\(outcome)")])
            // The probe is the engine's: its number, read in this turn, is all the recovery keeps of it.
            if outcome.initiatedReopen { begin(event, confirmed: false, now: now, probe: engineState().probe) }
        }
    }

    func awakeExit(_ event: WatchdogRegionExit, state: WatchdogEngineState, now: Date) {
        let recordedAt = [recentPoint(), lastPoint?.timestamp].compactMap { $0 }.max()
        let age = recordedAt.map { max(0, now.timeIntervalSince($0)) }
        if let age, age <= Self.freshSeconds {
            record("suppressed", ["seconds_since_last_point": .double(age)])
            return
        }
        let ageField = age.map(DiagnosticsValue.double) ?? .string("unknown")
        if episodeOpen(for: state.generation) {
            // The alert is out for this recording: retry recording, without another timer or alert. A retry
            // that started a new recording gives it its own alert deadline (DEC-057).
            let outcome = restart(.watchdog)
            record("retry", ["seconds_since_last_point": ageField, "action": .string("\(outcome)")])
            if outcome != .blocked, recovery == nil, !episodeOpen(for: engineState().generation) {
                begin(event, confirmed: true, now: now)
            }
            return
        }
        if let current = recovery {
            if current.confirmed {
                record("suppressed", ["seconds_since_last_point": ageField, "reason": .string("recovering")])
                return
            }
            // A probe is running: only a fix confidently outside the zones the engine's probe rests on now
            // is evidence of movement (none once the probe has ended).
            let evidence = Self.classify(event.fix, against: state.probeCircles, now: now)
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
        let generation = engineState().generation
        guard var current = recovery else {
            if opened, !episodeOpen(for: generation) { begin(event, confirmed: true, now: now) }
            return
        }
        if !current.confirmed {
            current.confirmed = true
            record("promoted", [:])
        }
        current.baseline = now
        if opened {
            // The reopen may have started a new recording (from idle): the recovery follows it.
            current.generation = generation
            if !current.extended {
                current.extended = true
                current.token = installTimer()
            }
        }
        recovery = current
        armStoppedAlert()
    }

    func begin(_ event: WatchdogRegionExit, confirmed: Bool, now: Date, probe: Int? = nil) {
        let token = installTimer()
        recovery = Recovery(
            token: token, confirmed: confirmed, startedAt: now, baseline: now, generation: engineState().generation,
            circle: event.circle, probe: probe)
        if confirmed { armStoppedAlert() }
    }

    /// The stopped episode is open for the recording `generation`: opened for it in this process, or
    /// adopted by it from an earlier process. Another recording's episode does not count.
    func episodeOpen(for generation: Int) -> Bool {
        episode.isStoppedEpisodeOpen() && episodeOwner == generation
    }

    /// An episode left open by an earlier process is adopted by the recording that sees it first, so it
    /// counts once, for that recording; it is never left without an owner (DEC-057).
    func adoptInheritedEpisode(for generation: Int) {
        guard episodeOwner == nil, episode.isStoppedEpisodeOpen() else { return }
        episodeOwner = generation
        record("episode_adopted", [:])
    }

    /// A tentative recovery rests on the engine's probe. Once that probe has ended (an edit, the end of zone
    /// observation, newer evidence, its stream ending) and the engine is not asleep, nothing re-validates the
    /// probe: the recovery falls back to an ordinary armed deadline and keeps its timer (DEC-057). A probe
    /// whose replacement went back to sleep stays tentative, since that sleep has its own exit signals.
    func followProbe(_ state: WatchdogEngineState) {
        guard var current = recovery, !current.confirmed, state.phase != .sleeping else { return }
        if let probe = current.probe, state.probe == probe, !state.probeCircles.isEmpty { return }
        current.confirmed = true
        recovery = current
        record("probe_ended", [:])
        armStoppedAlert()
    }

    /// Starts a grace timer and retires the previous one. `holdTime` keeps a background task open until the
    /// wait is over and any alert it decided has reached the notification centre (the app passes
    /// `BackgroundTimeGrant`). iOS ends that task after about 30 s, so the timer may run out only at the next
    /// wake: the alert scheduled for the same moment (`armStoppedAlert`) does not depend on it.
    func installTimer() -> Int {
        stoppedAlert.due = clock().addingTimeInterval(TimeInterval(Self.graceSeconds))
        stoppedAlert.armedFor = nil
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
        if recovery?.confirmed == true { withdrawStoppedAlert() }
        recovery = nil
        timerTask?.cancel()
        timerTask = nil
    }

    /// The grace period ran out: one turn reads the recovery, the engine and the last point. A confirmed
    /// recovery waits for a settling drain's outcome (an await boundary), for at most `settleSeconds` and
    /// `settleRounds` drains and only while its timer is not cancelled, and re-validates its token after
    /// it. Returns the queued alert scheduling, if it decided one.
    @discardableResult
    func expire(_ token: Int) async -> Task<Void, Never>? {
        guard recovery?.token == token else { return nil }
        followProbe(engineState())
        if recovery?.confirmed == true, engineState().phase == .settling {
            let settledInTime = await settleWithinDeadline(token)
            if !settledInTime { record("settle_timeout", [:]) }
        }
        guard !Task.isCancelled, let current = recovery, current.token == token else { return nil }
        recovery = nil
        timerTask = nil
        let alert = decide(current)
        // No alert and no new deadline: the one scheduled at the exit goes.
        if current.confirmed, alert == nil, recovery == nil { withdrawStoppedAlert() }
        return alert
    }

    /// Races the drain rounds against the settle deadline; cancelling the expiry cancels both. False when
    /// the deadline came first.
    func settleWithinDeadline(_ token: Int) async -> Bool {
        let wait = wait
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.settleRounds(token); return true }
            group.addTask {
                try? await wait(.seconds(Self.settleSeconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Waits for up to `settleRounds` drain outcomes while the recovery is still `token`'s and the engine
    /// is settling.
    func settleRounds(_ token: Int) async {
        for _ in 0..<Self.settleRounds {
            guard !Task.isCancelled, recovery?.token == token, engineState().phase == .settling else { return }
            await settled()
        }
    }

    /// The expiry's decision, in one main-actor turn.
    func decide(_ current: Recovery) -> Task<Void, Never>? {
        let state = engineState()
        let recorded = [recentPoint(), lastPoint?.timestamp].compactMap { $0 }.max()
        if state.stopped {
            record("abandoned", [:])
            return nil
        }
        if state.generation != current.generation {
            if let recorded, recorded > current.startedAt {
                record("abandoned", [:])
                return nil
            }
            // Another recording runs now and has recorded nothing since: nothing re-validated it, so it
            // gets its own deadline (DEC-057), on this recovery's evidence.
            record("rearmed", [:])
            var next = current
            next.generation = state.generation
            next.confirmed = true
            next.token = installTimer()
            recovery = next
            armStoppedAlert()
            return nil
        }
        if !current.confirmed {
            record("inconclusive", [:])
            // The probe found nothing: the engine returns to the sleep it probed, if nothing newer arrived.
            if let probe = current.probe { restoreSleep(probe) }
            return nil
        }
        // Only an installed sleep excuses the recovery: a drain still settling may yet open a silent stream.
        if state.phase == .sleeping, let evidence = state.sleepEvidence, evidence > current.baseline {
            record("re_slept", [:])
            return nil
        }
        if let recorded, recorded > current.startedAt {
            return nil
        }
        // The alert is already out for this recording; another recording's episode passes to this one.
        guard !episodeOpen(for: current.generation) else { return nil }
        return postAlert(for: current.generation)
    }

    /// Opens the stopped episode for `generation` and queues its alert, unless the one scheduled at the exit
    /// stands. The queued step re-validates the episode token and the recording before and after the
    /// notification centre call.
    func postAlert(for generation: Int) -> Task<Void, Never> {
        openStoppedEpisode(for: generation)
        let owner = episodeToken
        // The episode owns the alert from here: what closes it takes the alert back.
        stoppedAlert.maybePending = false
        let armed = stoppedAlert.generation
        let centre = centre
        return enqueueNotification { [weak self] in
            guard let self, self.ownsEpisode(owner) else { return }
            guard self.isCurrentRecording(generation) else {
                self.retireEpisode()
                await centre.remove(identifiers: [WatchdogIdentifiers.stoppedAlert])
                return
            }
            // Tapped or scheduled anew since the decision, or the one scheduled at the exit stands.
            guard self.stoppedAlert.generation == armed, !self.stoppedAlert.scheduled else { return }
            let result = await centre.scheduleReporting(Self.stoppedNotification(.immediate))
            self.recordNotification(result, reason: .notRunningWhileMoving)
            // An await boundary: a stop or a new recording during the call takes the delivered alert back.
            // A changed token means a later queued operation owns the alert now.
            guard self.ownsEpisode(owner) else { return }
            if self.isCurrentRecording(generation) {
                // Not added: the episode closes, so a later exit for this recording can alert again.
                if case .scheduled = result { return }
                return self.retireEpisode()
            }
            self.retireEpisode()
            await centre.remove(identifiers: [WatchdogIdentifiers.stoppedAlert])
        }
    }

    func ownsEpisode(_ token: Int) -> Bool { episodeToken == token && episode.isStoppedEpisodeOpen() }

    func isCurrentRecording(_ generation: Int) -> Bool {
        let state = engineState()
        return !state.stopped && state.generation == generation
    }

    /// The recording that failed is gone: its episode closes too, so a later failure alerts again.
    func retireEpisode() {
        setStoppedEpisode(false)
        episodeOwner = nil
        episodeToken += 1
        record("alert_retired", [:])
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
