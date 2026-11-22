import Foundation
import TrackexCore

/// An automatic recovery the shell asks for (`PhoneTrackingEngine.recover(_:)`).
public enum RecoveryTrigger: String, Sendable, Hashable {
    /// A significant-change or visit event found no open stream.
    case unheardEvent = "unheard_event"
    /// The app came to the foreground.
    case foreground
}

/// Automatic recovery and the watchdog's evidence (N22 fix round).
extension PhoneTrackingEngine {
    /// The shell's automatic recovery, never an authorised start: blocked after an explicit stop. Idle:
    /// starts recording. Streaming: an unheard significant-change or visit event means the producer ended
    /// on its own (an open stream always has a relay subscriber), so the stream reopens after its tail;
    /// a foreground activation reopens only a stream that has delivered no usable fix for
    /// `silentStreamSeconds`. A draining or sleeping engine already has its own way forward.
    public func recover(_ trigger: RecoveryTrigger) {
        if trigger == .foreground { recordWake(.foreground) }
        guard !stopBlocked else {
            diagnostics.record(TrackingPipeline.session("start_blocked", at: now()))
            return
        }
        switch phase {
        case .idle:
            start(launch: trigger == .foreground ? .user : .location)
        case .streaming(let run):
            let silent = !run.deliveredUsable && now().timeIntervalSince(run.openedAt) >= Self.silentStreamSeconds
            if trigger == .unheardEvent || silent { requestReopen(cause: trigger.rawValue) }
        case .draining, .sleeping:
            break
        }
    }

    /// The watchdog's probe ended inconclusive: if its replacement stream is still the current one and no
    /// newer evidence arrived, the engine returns to the sleep it probed, so the zone monitor and the
    /// fallback fix watch for the exit again (`zone` `restore`). Otherwise nothing changes.
    public func restoreProbedSleep() {
        guard let probing = probed else { return }
        probed = nil
        guard !stopBlocked, case .streaming(let run) = phase, run === probing.run,
              probing.candidate.fixTime >= (newestEvidence ?? .distantPast),
              let snapshot, Self.unchanged(probing.candidate.zones, in: snapshot) else { return }
        phase = .draining(run, Disposition(candidate: probing.candidate))
        seal(run)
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
