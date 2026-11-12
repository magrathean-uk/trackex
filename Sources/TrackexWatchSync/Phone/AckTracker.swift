import Foundation
import TrackexCore

public enum AckTrackerError: Error, Equatable {
    /// Sequences start at 1.
    case invalidSeq(Int)
}

/// Phone-side acknowledgement state of interface 7: which `(installID, seq)` batches are committed
/// and, per install, `ackedSeq`, the highest `n` such that batches `1...n` are all committed.
/// A pure value: the store records it in the same transaction as the batch's points.
public struct AckTracker: Sendable, Hashable, Codable {
    private struct Progress: Sendable, Hashable, Codable {
        var acked = 0
        /// Committed sequences above `acked + 1` (a gap remains below each).
        var above: Set<Int> = []
    }

    public enum Outcome: Sendable, Hashable {
        /// The batch is newly recorded; `ackedSeq` is the install's value after it.
        case recorded(ackedSeq: Int)
        /// The batch was already recorded; nothing changed.
        case repeated(ackedSeq: Int)

        public var ackedSeq: Int {
            switch self {
            case .recorded(let n), .repeated(let n): n
            }
        }
    }

    private var installs: [UUID: Progress] = [:]

    public init() {}

    public func contains(_ key: WatchBatchKey) -> Bool {
        guard let p = installs[key.installID] else { return false }
        return key.seq <= p.acked || p.above.contains(key.seq)
    }

    /// 0 when no batch `1...n` run is committed for the install.
    public func ackedSeq(installID: UUID) -> Int { installs[installID]?.acked ?? 0 }

    /// Records a committed batch and advances `ackedSeq` over every contiguous sequence.
    public mutating func record(_ key: WatchBatchKey) throws -> Outcome {
        guard key.seq >= 1 else { throw AckTrackerError.invalidSeq(key.seq) }
        if contains(key) { return .repeated(ackedSeq: ackedSeq(installID: key.installID)) }
        var p = installs[key.installID] ?? Progress()
        p.above.insert(key.seq)
        while p.above.remove(p.acked + 1) != nil { p.acked += 1 }
        installs[key.installID] = p
        return .recorded(ackedSeq: p.acked)
    }
}
