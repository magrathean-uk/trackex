import Foundation

/// The one preparation state behind the Diagnostics export actions (#312). Only one export is prepared at a
/// time; a partial result is described before the share sheet opens, with Share, Try Again and Cancel; and a
/// failure or warning belongs to the output that was asked for. Pure, so the sequence is tested without the
/// screen. It never holds log content, only the temporary file locations the owner is about to share.
public struct DiagnosticsExportFlow: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case logs, zones }

    public enum Phase: Sendable, Equatable {
        case idle
        case preparing(Kind)
        /// A result with a missing contribution, waiting for the owner's answer.
        case reviewing(Kind, urls: [URL], warning: String)
        /// The share sheet is open for these files.
        case sharing(Kind, urls: [URL])
    }

    public private(set) var phase: Phase = .idle
    /// The last failure and the output it belongs to; cleared when any export starts.
    public private(set) var failure: (kind: Kind, message: String)?
    private var ticket = 0

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.phase == rhs.phase && lhs.failure?.kind == rhs.failure?.kind && lhs.failure?.message == rhs.failure?.message
    }

    /// Both export actions are available only when nothing is being prepared, reviewed or shared.
    public var canStart: Bool { phase == .idle }

    public var preparing: Kind? {
        if case let .preparing(kind) = phase { kind } else { nil }
    }

    /// What the owner is told before sharing a partial result; nil for a complete one.
    public var reviewWarning: String? {
        if case let .reviewing(_, _, warning) = phase { warning } else { nil }
    }

    public var reviewKind: Kind? {
        if case let .reviewing(kind, _, _) = phase { kind } else { nil }
    }

    /// The files for the share sheet, nil while the sheet is closed.
    public var shareURLs: [URL]? {
        if case let .sharing(_, urls) = phase { urls } else { nil }
    }

    public func failure(for kind: Kind) -> String? {
        failure?.kind == kind ? failure?.message : nil
    }

    /// Starts an export; nil when another is already preparing, waiting for an answer or being shared (a
    /// second tap, or the other output's action). The returned ticket must be passed back on completion.
    public mutating func begin(_ kind: Kind) -> Int? {
        guard canStart else { return nil }
        ticket += 1
        failure = nil
        phase = .preparing(kind)
        return ticket
    }

    /// A finished export. A complete one goes straight to the share sheet; one with a missing contribution
    /// waits for the owner. A completion for an export that is no longer current is ignored.
    public mutating func finish(_ ticket: Int, urls: [URL], warning: String?) {
        guard ticket == self.ticket, case let .preparing(kind) = phase else { return }
        if let warning {
            phase = .reviewing(kind, urls: urls, warning: warning)
        } else {
            phase = .sharing(kind, urls: urls)
        }
    }

    /// A failed export: the actions come back and the message is kept for this output only.
    public mutating func fail(_ ticket: Int, message: String) {
        guard ticket == self.ticket, case let .preparing(kind) = phase else { return }
        failure = (kind, message)
        phase = .idle
    }

    /// "Share Anyway": opens the share sheet with what there is.
    public mutating func continueSharing() {
        guard case let .reviewing(kind, urls, _) = phase else { return }
        phase = .sharing(kind, urls: urls)
    }

    /// "Cancel" on the warning: nothing is shared.
    public mutating func cancelReview() {
        guard case .reviewing = phase else { return }
        phase = .idle
    }

    /// "Try Again" on the warning: drops the partial result and starts the same output again.
    public mutating func retry() -> (kind: Kind, ticket: Int)? {
        guard case let .reviewing(kind, _, _) = phase else { return nil }
        phase = .idle
        guard let ticket = begin(kind) else { return nil }
        return (kind, ticket)
    }

    /// The share sheet closed, shared or not.
    public mutating func sharingEnded() {
        guard case .sharing = phase else { return }
        phase = .idle
    }
}
