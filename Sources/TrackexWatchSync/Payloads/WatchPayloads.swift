import Foundation
import TrackexCore

/// The watch's tracking state, reported in its application context (interface 7) and held by
/// `WatchTrackingPolicy`. Raw value is the wire spelling.
public enum WatchState: String, Sendable, Hashable, Codable, CaseIterable {
    /// No location session: not armed.
    case idle
    /// Armed: a dormant location session while the phone is present.
    case dormant
    /// Full tracking: the phone is absent.
    case full
    /// Tracking is wanted but the watch is inside a zone, so its GPS sleeps.
    case zoneSleep = "zone-sleep"
    /// Tracking was switched off by the user.
    case stopped
    /// After a watch restart: the session is gone until the user re-arms.
    case needsReArm = "needs-re-arm"

    /// Armed: the watch records, or starts to on its own (the phone leaving, a zone exit). Sample data stays
    /// refused while the watch's last word is one of these, so it never records real history meanwhile.
    public var mayRecord: Bool {
        switch self {
        case .dormant, .full, .zoneSleep: true
        case .idle, .stopped, .needsReArm: false
        }
    }
}

/// The acknowledgement the phone publishes: every batch `1...ackedSeq` of `installID` is committed.
public struct WatchAck: Sendable, Hashable {
    public var installID: UUID
    public var ackedSeq: Int

    public init(installID: UUID, ackedSeq: Int) {
        self.installID = installID
        self.ackedSeq = ackedSeq
    }
}

/// Phone to watch application context (`watch-phone-context.schema.json`), always sent whole.
public struct PhoneContext: Sendable, Hashable {
    public var heartbeatAt: Date
    public var zones: [ZoneCircle]
    /// Heartbeat age, in seconds (30 to 3600), after which the watch treats the phone as absent.
    public var staleAfterSeconds: Int
    public var configVersion: Int
    /// Nil until the phone has committed a batch of the watch's current install.
    public var ack: WatchAck?

    public init(
        heartbeatAt: Date, zones: [ZoneCircle], staleAfterSeconds: Int, configVersion: Int, ack: WatchAck?
    ) {
        self.heartbeatAt = heartbeatAt
        self.zones = zones
        self.staleAfterSeconds = staleAfterSeconds
        self.configVersion = configVersion
        self.ack = ack
    }
}

/// Watch to phone `transferUserInfo` batch (`watch-batch.schema.json`).
public struct WatchBatch: Sendable, Hashable {
    public var installID: UUID
    /// Starts at 1; persisted before the batch is sent and never reused for one `installID`.
    public var seq: Int
    /// 1 to `Contract.maxWatchBatchPoints` points, each with source `watch`.
    public var points: [Point]

    public init(installID: UUID, seq: Int, points: [Point]) {
        self.installID = installID
        self.seq = seq
        self.points = points
    }

    public var key: WatchBatchKey { WatchBatchKey(installID: installID, seq: seq) }
}

/// Watch to phone application context (`watch-context.schema.json`).
public struct WatchContext: Sendable, Hashable {
    /// Optional WatchConnectivity metadata, carried outside the versioned context body.
    public static let waitingPointsKey = "trackex.watchWaitingPoints"
    public var installID: UUID
    public var state: WatchState
    /// The highest sequence the watch has assigned; 0 before its first batch.
    public var lastSeq: Int
    /// Schema 2: the watch's floor. Every batch `1...ackedSeq` was acknowledged by a phone and deleted on the
    /// watch, so it is never sent again; at most `lastSeq`. Nil for a schema 1 context, which has no floor.
    public var ackedSeq: Int?

    public var waitingPoints: Int?

    public init(installID: UUID, state: WatchState, lastSeq: Int, ackedSeq: Int? = nil, waitingPoints: Int? = nil) {
        self.installID = installID
        self.state = state
        self.lastSeq = lastSeq
        self.ackedSeq = ackedSeq
        self.waitingPoints = waitingPoints
    }
}
