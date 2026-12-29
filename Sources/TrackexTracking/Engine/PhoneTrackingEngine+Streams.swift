import Foundation
import TrackexCore

/// Streams: open, seal, drain and what follows a drain (N22).
extension PhoneTrackingEngine {
    // MARK: Recording

    /// From idle: reuses or creates the sessions, opens the first stream, then the zone observation.
    func openRecording(launch reason: LaunchReason) {
        // After a stream that ended on its own the sessions are still held, with their monitors
        // registered: a restart reuses them instead of registering the monitors a second time.
        if sessions == nil { sessions = source.beginSessions() }
        generation += 1
        newestEvidence = nil
        probing = nil
        let run = openStream()
        var started = TrackingPipeline.session("started", at: now())
        started.fields["launch"] = .string(reason.rawValue)
        diagnostics.record(started)
        observeZones()
        run.consumer = Task { await self.consume(run) }
    }

    /// Opens one stream and makes it current. The caller starts its consumer.
    func openStream() -> StreamRun {
        streams += 1
        let run = StreamRun(number: streams, subscription: source.updates(), openedAt: now())
        phase = .streaming(run)
        onRunChange?(true)
        probe?(.opened(run.number))
        return run
    }

    /// A replacement stream for the current recording, after a drain or a wake.
    @discardableResult
    func reopen(cause: String) -> StreamRun {
        let run = openStream()
        var line = TrackingPipeline.session("reopened", at: now())
        line.fields["cause"] = .string(cause)
        line.fields["stream"] = .int(run.number)
        diagnostics.record(line)
        run.consumer = Task { await self.consume(run) }
        return run
    }

    /// Seals the current stream for a reopen, or marks the draining one for a reopen. False when a reopen
    /// of the draining stream was already pending (or nothing streams). A watchdog `probe` of a drain that
    /// would sleep starts a probe that is pending in the drain: its restore can still withdraw the reopen. A
    /// later reopen for any other cause makes the pending reopen its own, which no restore withdraws.
    @discardableResult
    func requestReopen(cause: String, probe: Bool = false) -> Bool {
        switch phase {
        case .streaming(let run):
            phase = .draining(run, Disposition(reopen: cause))
            seal(run)
            return true
        case .draining(let run, var disposition):
            guard disposition.reopen == nil else {
                if !probe, disposition.probe {
                    disposition.reopen = cause
                    disposition.probe = false
                    phase = .draining(run, disposition)
                    probing = nil
                }
                return false
            }
            disposition.reopen = cause
            if probe {
                disposition.probe = true
                probes += 1
                probing = WatchdogProbe(number: probes, candidate: nil, run: nil)
            }
            phase = .draining(run, disposition)
            return true
        case .idle, .sleeping:
            return false
        }
    }

    func seal(_ run: StreamRun) {
        run.subscription.finishProducing()
        probe?(.sealed(run.number))
    }

    func owns(_ run: StreamRun) -> Bool {
        switch phase {
        case .streaming(let current), .draining(let current, _): current === run
        case .idle, .sleeping: false
        }
    }

    /// Consumes one stream to its end, in order, then applies what follows. Waits for the recording's
    /// first zone snapshot before the first event. Stops at once when a stop revokes the stream. Events the
    /// subscription held from before it was opened come first, each at the time it arrived.
    func consume(_ run: StreamRun) async {
        await awaitSnapshot()
        guard owns(run) else { return }
        for held in run.subscription.replay {
            guard owns(run) else { return }
            guard await handleOwned(held.event, in: run, at: held.receivedAt) else { return }
        }
        if let event = run.recoveryEvent {
            run.recoveryEvent = nil
            guard await handleOwned(event, in: run) else { return }
        }
        for await event in run.subscription.stream {
            guard owns(run) else { return }
            guard await handleOwned(event, in: run) else { return }
        }
        guard owns(run) else { return }
        completed(run)
    }

    /// Handles one event and waits for the commit it enqueued; false once the run is no longer current.
    private func handleOwned(_ event: LocationEvent, in run: StreamRun, at time: Date? = nil) async -> Bool {
        guard let commit = handle(event, in: run, at: time) else { return true }
        await commit.value
        return owns(run)
    }

    /// Runs one event through the pipeline, as arriving at `time` (now when nil); returns the commit it
    /// enqueued, if any.
    func handle(_ event: LocationEvent, in run: StreamRun, at time: Date? = nil) -> Task<Void, Never>? {
        let time = time ?? now()
        pause.note(event)
        pipelineUntouched = false
        let stayBefore = pipeline.stay
        let owedBefore = pipeline.owesBreak
        let wasStationary = pipeline.isStationary
        let step = pipeline.handle(event, now: time, zones: zones)
        for line in step.diagnostics { diagnostics.record(line) }
        if let line = pause.update(event, stationary: pipeline.isStationary, paused: !wasStationary, at: time) {
            diagnostics.record(line)
        }
        let commits = !step.points.isEmpty || step.endsStream
        // A step that commits saves its stay with the commit, in one write, so the checkpoint never runs
        // ahead of the marker that goes with it (#143). Without a commit, a changed stay or owed break is saved
        // now: the process may end before anything else writes (#164, #187).
        if !commits, pipeline.stay != stayBefore || pipeline.owesBreak != owedBefore { persist() }
        if pipeline.isStationary != wasStationary { noteActivity() }
        if let fix = step.usableFix {
            noteUsable(fix, sleepZones: step.sleepZones, in: run)
            onUsableFix?()
        }
        guard commits else { return nil }
        return enqueueCommit(step.points, endOfStream: step.endsStream)
    }

    /// A usable inside fix makes (or renews) the sleep candidate and seals the stream; a usable outside
    /// fix clears the candidate. Only a fix newer than every earlier one counts, so a delayed fix from the
    /// other feed cannot undo newer evidence.
    func noteUsable(_ fix: UsableFix, sleepZones: [ZoneCircle], in run: StreamRun) {
        run.lastUsableAt = now()
        if let newest = newestEvidence, fix.time <= newest { return }
        newestEvidence = fix.time
        if fix.inside, !sleepZones.isEmpty, let snapshot {
            let members = snapshot.filter { sleepZones.contains(ZoneSet(circles: [$0.circle]).circles[0]) }
            let candidate = SleepCandidate(circles: sleepZones, zones: members, fixTime: fix.time)
            switch phase {
            case .streaming(let current) where current === run:
                phase = .draining(run, Disposition(candidate: candidate))
                seal(run)
            case .draining(let current, var disposition) where current === run:
                disposition.candidate = candidate
                phase = .draining(run, disposition)
            default:
                break
            }
        } else if !fix.inside, case .draining(let current, var disposition) = phase, current === run,
                  disposition.candidate != nil {
            disposition.candidate = nil
            phase = .draining(run, disposition)
        }
    }

    /// The consumer saw the end of its stream: one place decides what follows, in this turn.
    func completed(_ run: StreamRun) {
        let dropped = run.subscription.overflow()
        if dropped > 0 {
            var line = TrackingPipeline.session("buffer_overflow", at: now())
            line.fields["dropped"] = .int(dropped)
            diagnostics.record(line)
        }
        switch phase {
        case .streaming(let current) where current === run:
            ended()
        case .draining(let current, let disposition) where current === run:
            probe?(.drained(run.number))
            // A probe pending in this drain moves to the replacement with the candidate the drain ended
            // with; any other probe ends with the drain.
            var carried = disposition.probe && probing?.run == nil ? probing : nil
            probing = nil
            if let cause = disposition.reopen {
                let replacement = reopen(cause: cause)
                // A restore returns to this candidate, so the fixes this drain retained are checked against it
                // now, as an ordinary drain checks them before it sleeps.
                if carried != nil, let candidate = disposition.validCandidate {
                    guard !heedUnheardExit(in: disposition, from: candidate) else { return }
                    carried?.candidate = candidate
                    carried?.run = replacement
                    probing = carried
                }
            } else {
                sleepOrReopen(after: disposition)
            }
        default:
            break
        }
    }

    /// A drain without an explicit reopen sleeps on its candidate if the candidate still matches the latest
    /// snapshot and no newer fix nobody heard lies confidently outside it; otherwise a new stream opens.
    func sleepOrReopen(after disposition: Disposition) {
        guard let candidate = disposition.validCandidate, !candidate.zones.isEmpty, let snapshot,
              Self.unchanged(candidate.zones, in: snapshot) else {
            let invalidated = disposition.invalidated || disposition.candidate != nil
            reopen(cause: invalidated ? "sleep_invalidated" : "sleep_cleared")
            return
        }
        if heedUnheardExit(in: disposition, from: candidate) {
            reopen(cause: "unheard_exit")
            return
        }
        enterSleep(candidate)
    }

    /// Whether a fix nobody heard during the drain is newer than the candidate and confidently outside it. If so,
    /// evidence moves forward to the newest such fix. All retained fixes count, so a later coarse one hides none.
    private func heedUnheardExit(in disposition: Disposition, from candidate: SleepCandidate) -> Bool {
        let exits = disposition.unheard.filter {
            $0.timestamp > candidate.fixTime && Self.isConfidentlyOutside($0, candidate.circles)
        }
        guard let time = exits.map(\.timestamp).max() else { return false }
        recordUnheardExit()
        newestEvidence = max(newestEvidence ?? time, time)
        return true
    }

    /// The stream finished on its own (the live stream gave up after its bounded restarts): release the
    /// held point and become idle, so a foreground activation or the watchdog starts it again. The
    /// sessions stay, and with them the significant-change and visit monitors. Ending the stream also ends
    /// the filter's view of the raw track, so a zone passed before the next recording would leave no trace:
    /// the next point carries the break instead, and no reader joins the two sides across the outage.
    func ended() {
        breakOwed = true
        enqueueCommit([], endOfStream: true)
        phase = .idle
        onRunChange?(false)
        endObservation()
        var line = TrackingPipeline.session("ended", at: now())
        line.fields["points"] = .int(emittedCount)
        diagnostics.record(line)
        resumeIdleWaiters()
    }
}

extension PhoneTrackingEngine {
    /// The pause region reported an exit (`coordinate`: Core Location's recent fix, if any). Idle (an iOS
    /// relaunch, or a stream that ended): starts recording. Paused: ends the pause and reopens the stream
    /// through the shared drain. Logs `wake` `pause_exit` with the `action` taken.
    public func pauseRegionDidExit(at coordinate: Coordinate? = nil) {
        pause.noteExit(at: coordinate)
        let action: PauseExitAction = !isRunning ? .started
            : isZoneSleeping ? .zoneSleep : pipeline.isStationary ? .resumed : .running
        diagnostics.record(pause.exitLine(action, at: now()))
        switch action {
        case .started:
            // The stream gave up while paused: that pause is over too, or the new recording would still count as
            // paused and no silent alert would be armed for it.
            if pipeline.isStationary {
                pipeline.resume(at: now())
                pause.reset()
            }
            start(launch: .location)
        case .resumed:
            pipeline.resume(at: now())
            pause.reset()
            noteActivity()
            diagnostics.record(TrackingPipeline.session("resumed", at: now()))
            requestReopen(cause: WakeTrigger.pauseExit.rawValue)
        case .zoneSleep, .running:
            break
        }
    }

    /// Stops monitoring the pause region, so it no longer relaunches the app (the Diagnostics screen's
    /// "Stop relaunch services and exit").
    public func stopPauseRegion() {
        pause.monitor?.stopPause()
    }
}
