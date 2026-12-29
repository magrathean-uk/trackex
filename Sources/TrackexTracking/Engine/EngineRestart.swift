import Foundation

/// Why something outside the engine asked it to restart recording.
public enum EngineRestartCause: String, Sendable, Hashable {
    /// A watchdog region exit with evidence of movement (or an outage the watchdog confirmed).
    case watchdog
    /// A watchdog region exit without a usable fix while asleep in a zone: a tentative probe.
    case watchdogProbe = "watchdog_probe"
    /// G tapped "Tap to resume" (permission-gated in the shell); also lifts an explicit stop's block.
    case tap
}

/// What a restart request did.
public enum EngineRestartOutcome: Sendable, Hashable {
    /// The engine was idle and started a recording.
    case started
    /// The current stream was sealed; a replacement opens once it has drained.
    case reopening
    /// A zone sleep was retired and a stream opened.
    case woke
    /// A reopen of the draining stream was already pending.
    case coalesced
    /// Nothing opened: an explicit stop blocks automatic recovery, or the zones are not settled.
    case blocked

    /// The request opened, or will open, a new stream.
    public var initiatedReopen: Bool { self == .started || self == .reopening || self == .woke }
}
