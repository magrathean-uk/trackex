import Foundation
import TrackexCore

/// Watch tracking mechanism carried in the phone context (interface 7): `a` zero touch, `b` one press.
public enum WatchMode: String, Sendable, Hashable, Codable, CaseIterable {
    case a, b
}

/// The watch's tracking state, reported in its application context (interface 7) and held by
/// `WatchTrackingPolicy`. Raw value is the wire spelling.
public enum WatchState: String, Sendable, Hashable, Codable, CaseIterable {
    /// No location session: mechanism B waiting for a press, or mechanism A not armed.
    case idle
    /// Mechanism A armed: a dormant location session while the phone is present.
    case dormant
    /// Full tracking: the phone is absent (A) or tracking was started by a press (B).
    case full
    /// Tracking is wanted but the watch is inside a zone, so its GPS sleeps.
    case zoneSleep = "zone-sleep"
    /// Tracking was switched off by the user.
    case stopped
    /// Mechanism A after a watch restart: the session is gone until the user re-arms.
    case needsReArm = "needs-re-arm"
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
    public var mode: WatchMode
    /// Heartbeat age, in seconds (30 to 3600), after which the watch treats the phone as absent.
    public var staleAfterSeconds: Int
    public var configVersion: Int
    /// Nil until the phone has committed a batch of the watch's current install.
    public var ack: WatchAck?

    public init(
        heartbeatAt: Date, zones: [ZoneCircle], mode: WatchMode, staleAfterSeconds: Int, configVersion: Int, ack: WatchAck?
    ) {
        self.heartbeatAt = heartbeatAt
        self.zones = zones
        self.mode = mode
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
    public var installID: UUID
    public var state: WatchState
    /// The highest sequence the watch has assigned; 0 before its first batch.
    public var lastSeq: Int

    public init(installID: UUID, state: WatchState, lastSeq: Int) {
        self.installID = installID
        self.state = state
        self.lastSeq = lastSeq
    }
}
