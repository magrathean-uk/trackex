import Foundation
import TrackexCore

/// An automatic recovery the shell asks for (`PhoneTrackingEngine.recover(_:)`).
public enum RecoveryTrigger: String, Sendable, Hashable {
    /// A significant-change or visit event found no open stream.
    case unheardEvent = "unheard_event"
    /// The app came to the foreground.
    case foreground
}

/// Automatic recovery and the watchdog's evidence (N22 fix rounds). Each entry point is a step that runs
/// after an await somewhere else (a queued shell callback, a watchdog timer): it acts only for the identity
/// it carries (relay epoch, probe number) or on evidence newer than the engine's, never on a stale view.
extension PhoneTrackingEngine {
    /// A foreground activation reopens a stream that has delivered no usable fix for this long.
    static let silentStreamSeconds: TimeInterval = 60
    /// The same for a stream that delivered fixes, is not paused and then went silent.
    static let silentAfterFixSeconds: TimeInterval = 120

    /// The shell's automatic recovery, never an authorised start: blocked after an explicit stop. Idle:
    /// starts recording. Streaming: a foreground activation reopens only a silent stream (`isSilent`);
    /// `.unheardEvent` is an unheard event of unknown identity
    /// (`recover(unheard:)`). A draining or sleeping engine already has its own way forward.
    public func recover(_ trigger: RecoveryTrigger) {
        switch trigger {
        case .unheardEvent:
            recover(unheard: UnheardLocationEvent(sample: nil, epoch: .max))
        case .foreground:
            recordWake(.foreground)
            guard !stopBlocked else { return blockedStart() }
            switch phase {
            case .idle:
                start(launch: .user)
            case .streaming(let run):
                if isSilent(run) { requestReopen(cause: trigger.rawValue) }
            case .draining, .sleeping:
                break
            }
        }
    }

    /// The stream has had no usable fix for `silentStreamSeconds` since it opened, or for `silentAfterFixSeconds`
    /// since its last one while not paused (a pause delivers none). The second is well inside the ten minutes of
    /// the "Tracking is off" alert, so opening the app after that alert always reopens the stream it was about.
    func isSilent(_ run: StreamRun) -> Bool {
        guard let last = run.lastUsableAt else {
            return now().timeIntervalSince(run.openedAt) >= Self.silentStreamSeconds
        }
        return !pipeline.isStationary && now().timeIntervalSince(last) >= Self.silentAfterFixSeconds
    }

    /// A significant-change or visit event no subscription heard (the shell forwards `LocationRelay`'s
    /// callback). Never an authorised start: blocked after an explicit stop. Idle: starts recording, and the
    /// new stream's consumer handles the event first (a visit as a visit), after the recording's first zone
    /// snapshot.
    /// Streaming: the producer ended on its own (an open stream always has a relay subscriber), so the
    /// stream reopens after its tail, unless the event was observed before this stream subscribed (its
    /// epoch is older), when it says nothing about it; its position still counts against a probed sleep
    /// (`heedLateExit`). Draining towards or asleep in zones: nothing was
    /// subscribed to hear it, so the engine stands in for the sleep's fallback (`standInForFallback`).
    public func recover(unheard event: UnheardLocationEvent) {
        guard !stopBlocked else { return blockedStart() }
        switch phase {
        case .idle:
            start(launch: .location)
            // The new stream does not replay the event that woke the engine: its first run handles it.
            if let woke = event.event, case .streaming(let run) = phase { run.recoveryEvent = woke }
        case .streaming(let run):
            guard run.subscription.epoch <= event.epoch else {
                if let sample = event.sample { heedLateExit(sample, in: run) }
                return
            }
            requestReopen(cause: RecoveryTrigger.unheardEvent.rawValue)
        case .draining, .sleeping:
            if let sample = event.sample { standInForFallback(sample) }
        }
    }

    /// A fix observed before `run` subscribed but delivered after the drain ended, so the drain could not retain it.
    /// Newer than the inside fix a probe would restore, and confidently outside its zones, it rules that sleep out.
    private func heedLateExit(_ sample: LocationSample, in run: StreamRun) {
        guard let probe = probing, probe.run === run, let candidate = probe.candidate,
              sample.timestamp > candidate.fixTime, Self.isConfidentlyOutside(sample, candidate.circles) else { return }
        recordUnheardExit()
        noteOutsideEvidence(at: sample.timestamp)
    }

    /// A fix nobody heard, newer than any evidence the recording has. Asleep: one confidently outside the
    /// sleep's zones (by more than its accuracy and the exit margin, as the fallback decides) wakes it. Draining: one confidently
    /// outside the candidate drops it, so the drain reopens; any other is kept with the drain's pending
    /// outside evidence, because a buffered fix can still replace the candidate, and is re-checked against
    /// the candidate the drain actually ends with before it sleeps (`sleepOrReopen`, N22 fix rounds 3, 4).
    func standInForFallback(_ sample: LocationSample) {
        guard sample.horizontalAccuracy >= 0, newestEvidence.map({ sample.timestamp > $0 }) ?? true else { return }
        switch phase {
        case .sleeping(let sleep):
            guard ZoneExitHysteresis.confirmsExit(sample, from: sleep.circles) else { return }
            recordUnheardExit()
            newestEvidence = sample.timestamp
            wake(sleep, trigger: .zoneExit)
        case .draining(let run, var disposition):
            if let candidate = disposition.candidate, Self.isConfidentlyOutside(sample, candidate.circles) {
                recordUnheardExit()
                noteOutsideEvidence(at: sample.timestamp)
            } else {
                disposition.unheard.append(sample)
                phase = .draining(run, disposition)
            }
        case .idle, .streaming:
            return
        }
    }

    /// Clear of every circle by the fix's accuracy (`ZoneSet.withholds`, so an unknown accuracy is not clear). A drain
    /// uses it to decide against a sleep it has not entered yet (erring towards recording); waking a sleep takes the
    /// exit margin as well.
    static func isConfidentlyOutside(_ sample: LocationSample, _ circles: [ZoneCircle]) -> Bool {
        !circles.isEmpty && !ZoneSet(circles: circles).withholds(TrackingPipeline.point(from: sample))
    }

    func recordUnheardExit() {
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: ["transition": .string("unheard_exit")]))
    }

    func blockedStart() {
        diagnostics.record(TrackingPipeline.session("start_blocked", at: now()))
    }

    /// Whether the engine is recording movement (`moving`: a stream is open and not paused), has gone
    /// legitimately quiet (an explicit stop, a zone sleep, a pause), or has no opinion (`nil`: idle
    /// before a start or after a stream gave up, and a drain deciding on a sleep), which leaves the
    /// silent-tracking alert as it is.
    public var activity: TrackingActivity? {
        if stopBlocked { return .quiet(.stop) }
        switch phase {
        case .idle: return nil
        case .sleeping: return .quiet(.zoneSleep)
        case .draining(_, let disposition) where disposition.validCandidate != nil: return nil
        case .streaming, .draining: return pipeline.isStationary ? .quiet(.pause) : .moving
        }
    }

    func phaseChanged() {
        if !isDraining(phase) { resumeSettleWaiters() }
        noteActivity()
    }

    /// Reports `activity` to `onActivity` when it changed.
    func noteActivity() {
        guard let current = activity, current != reportedActivity else { return }
        reportedActivity = current
        onActivity?(current)
    }

    /// What the watchdog needs to classify a region exit, read in the same main-actor turn: the phase, the
    /// zones it may be asleep in, and the current probe with the zones it rests on now.
    public var watchdogState: WatchdogEngineState {
        var state = phaseState
        if let current = currentProbe {
            state.probe = current.number
            state.probeCircles = current.circles
        }
        return state
    }

    var phaseState: WatchdogEngineState {
        switch phase {
        case .idle:
            WatchdogEngineState(phase: .idle, generation: generation, stopped: stopBlocked)
        case .draining(_, let disposition) where disposition.validCandidate != nil:
            // Possibly asleep: the drain may still end in a sleep on this candidate.
            WatchdogEngineState(
                phase: .settling, sleepingCircles: disposition.validCandidate?.circles ?? [],
                sleepEvidence: disposition.validCandidate?.fixTime, generation: generation, stopped: stopBlocked)
        case .streaming, .draining:
            WatchdogEngineState(phase: .awake, generation: generation, stopped: stopBlocked)
        case .sleeping(let sleep):
            WatchdogEngineState(
                phase: .sleeping, sleepingCircles: sleep.circles, sleepEvidence: sleep.evidence,
                generation: generation, stopped: stopBlocked)
        }
    }

    /// Returns once the engine is not draining: the current drain has decided what follows (a sleep, a
    /// replacement stream, or idle after a stop), or once the waiting task is cancelled (the watchdog bounds
    /// its wait). The caller re-validates whatever it captured before.
    public func settled() async {
        guard isDraining(phase) else { return }
        settleWaiterCount += 1
        let id = settleWaiterCount
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !isDraining(phase) {
                    continuation.resume()
                } else {
                    settleWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settleWaiters.removeValue(forKey: id)?.resume() }
        }
    }

    /// The current probe and the zones it rests on now: the drain's valid candidate while the probe's
    /// reopen is pending, then the candidate that drain ended with while its replacement streams and no
    /// newer evidence arrived. Nil once the probe has ended or rests on nothing.
    var currentProbe: (number: Int, circles: [ZoneCircle])? {
        guard let probing else { return nil }
        guard let run = probing.run else {
            guard case .draining(_, let disposition) = phase, disposition.probe,
                  let candidate = disposition.validCandidate else { return nil }
            return (probing.number, candidate.circles)
        }
        guard case .streaming(let current) = phase, current === run, let candidate = probing.candidate,
              candidate.fixTime >= (newestEvidence ?? .distantPast) else { return nil }
        return (probing.number, candidate.circles)
    }

    /// The watchdog's probe `number` ended inconclusive. Acts only for that probe: while its reopen is
    /// still pending in the drain, the reopen is withdrawn so the drain ends in its sleep; while its
    /// replacement streams and no newer evidence arrived, the engine drains back into the sleep it probed,
    /// so the zone monitor and the fallback watch for the exit again. Logs `zone` `restore`.
    public func restoreProbedSleep(probe number: Int) {
        guard let current = probing, current.number == number else { return }
        probing = nil
        guard !stopBlocked else { return }
        switch phase {
        case .draining(let run, var disposition) where current.run == nil && disposition.probe:
            disposition.reopen = nil
            disposition.probe = false
            phase = .draining(run, disposition)
        case .streaming(let run) where run === current.run:
            guard let candidate = current.candidate, candidate.fixTime >= (newestEvidence ?? .distantPast),
                  let snapshot, Self.unchanged(candidate.zones, in: snapshot) else { return }
            phase = .draining(run, Disposition(candidate: candidate))
            seal(run)
        default:
            return
        }
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: ["transition": .string("restore")]))
    }

    /// The watchdog saw a fix confidently outside the sleeping or candidate zones at `time`: evidence moves
    /// forward to it, and a draining candidate resting on an older inside fix is dropped.
    public func noteOutsideEvidence(at time: Date) {
        guard !isIdle(phase) else { return }
        if newestEvidence.map({ time > $0 }) ?? true { newestEvidence = time }
        if case .draining(let run, var disposition) = phase, let candidate = disposition.candidate,
           candidate.fixTime < time {
            disposition.candidate = nil
            phase = .draining(run, disposition)
        }
    }
}
