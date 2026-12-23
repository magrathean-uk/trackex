import Foundation
import Synchronization
import os

/// The single-use invitation printed by `trackex-hub invite` (interface 6).
public struct HubInvitation: Sendable, Hashable {
    public var hubURL: URL
    /// Lowercase hex SHA-256 of the hub's leaf certificate DER.
    public var tlsPin: String
    public var code: String
    public var expiresAt: Date

    public init(hubURL: URL, tlsPin: String, code: String, expiresAt: Date) {
        self.hubURL = hubURL
        self.tlsPin = tlsPin
        self.code = code
        self.expiresAt = expiresAt
    }
}

/// What the app may know about its pairing. The bearer itself stays in the Keychain.
public struct HubCredential: Sendable, Hashable {
    public var hubURL: URL
    public var tlsPin: String
    public var deviceID: UUID
    public var expiresAt: Date
    /// True when a rotate reply carried `"reason":"max_lifetime"`: the bearer cannot be
    /// extended and G must re-pair before `expiresAt`.
    public var atMaxLifetime: Bool

    public init(hubURL: URL, tlsPin: String, deviceID: UUID, expiresAt: Date, atMaxLifetime: Bool = false) {
        self.hubURL = hubURL
        self.tlsPin = tlsPin
        self.deviceID = deviceID
        self.expiresAt = expiresAt
        self.atMaxLifetime = atMaxLifetime
    }
}

public enum PairingState: Sendable, Hashable {
    case unpaired
    case paired(HubCredential)
}

/// A history reply: `notModified` answers a matching `If-None-Match` (HTTP 304).
public enum HubResult<Value: Sendable>: Sendable {
    case notModified
    case fresh(Value, etag: String?)
}

extension HubResult: Equatable where Value: Equatable {}

public enum TrackPeriod: Sendable, Hashable {
    case all
    case year(Int)
    case month(year: Int, month: Int)
    case day(LocalDay)

    /// Query values for `period` and `at` (nil for `all`).
    public var query: (period: String, at: String?) {
        switch self {
        case .all: ("all", nil)
        case let .year(year): ("year", String(format: "%04d", year))
        case let .month(year, month): ("month", String(format: "%04d-%02d", year, month))
        case let .day(day): ("day", day.description)
        }
    }
}

/// One entry of `GET /v1/days`.
public struct DaySummary: Sendable, Hashable {
    public var date: LocalDay
    public var distanceMetres: Double
    public var durationSeconds: Int
    /// Nil when no displayed point has a known speed.
    public var maxSpeed: Double?
    public var pointCount: Int
    /// Set by the phone, never sent by the hub: an area deletion the hub had not confirmed when this summary
    /// was requested may cover some of its points, so its figures may still count removed points.
    public var figuresPending: Bool

    public init(
        date: LocalDay, distanceMetres: Double, durationSeconds: Int, maxSpeed: Double?, pointCount: Int,
        figuresPending: Bool = false
    ) {
        self.date = date
        self.distanceMetres = distanceMetres
        self.durationSeconds = durationSeconds
        self.maxSpeed = maxSpeed
        self.pointCount = pointCount
        self.figuresPending = figuresPending
    }
}

public struct DaysPage: Sendable, Hashable {
    public var days: [DaySummary]
    public var cursor: String?

    public init(days: [DaySummary], cursor: String?) {
        self.days = days
        self.cursor = cursor
    }
}

public struct DayDetailPage: Sendable, Hashable {
    public var date: LocalDay
    public var points: [Point]
    public var cursor: String?

    public init(date: LocalDay, points: [Point], cursor: String?) {
        self.date = date
        self.points = points
        self.cursor = cursor
    }
}

/// One route segment as drawn at a level.
public struct TrackLine: Sendable, Hashable {
    public var coordinates: [Coordinate]
    public var source: PointSource
    public var meanSpeed: Double?
    public var visits: Int
    /// Circles a clip cut this line at (a deleted area learnt after the read, or applied to it): the renderer
    /// ends it flat and keeps its stroke and halo out of them, so no pixel is lit inside (APP-06). Never on the wire.
    public var cutAt: [ZoneCircle]

    public init(
        coordinates: [Coordinate], source: PointSource, meanSpeed: Double?, visits: Int, cutAt: [ZoneCircle] = []
    ) {
        self.coordinates = coordinates
        self.source = source
        self.meanSpeed = meanSpeed
        self.visits = visits
        self.cutAt = cutAt
    }
}

/// One day of `GET /v1/tracks` (one MultiLineString feature).
public struct DayTrack: Sendable, Hashable {
    public var date: LocalDay
    public var lines: [TrackLine]

    public init(date: LocalDay, lines: [TrackLine]) {
        self.date = date
        self.lines = lines
    }
}

public struct TracksPage: Sendable, Hashable {
    public var period: TrackPeriod
    public var level: Int
    public var days: [DayTrack]
    public var cursor: String?
    /// The hub left out cold days past its build budget (`Cache-Control: no-store`, no `ETag`); never final.
    public var partial: Bool

    public init(period: TrackPeriod, level: Int, days: [DayTrack], cursor: String?, partial: Bool = false) {
        self.period = period
        self.level = level
        self.days = days
        self.cursor = cursor
        self.partial = partial
    }
}

public enum HubError: Error, Sendable, Hashable {
    case notPaired
    /// 401: missing, wrong or revoked bearer.
    case unauthorized
    /// The server certificate's SHA-256 differs from the pinned one; nothing was sent.
    case pinMismatch
    /// No connection (tunnel off, hub down, timeout).
    case unreachable
    /// 4xx with the error envelope: the request is invalid and must not be retried unchanged.
    case rejected(status: Int, code: String, message: String)
    /// 5xx or any other failure worth retrying later.
    case server(status: Int, code: String?)
    /// A 2xx reply that does not match its schema.
    case malformedReply

    public var holdsRecoveredHistory: Bool {
        switch self {
        case .server(status: 503, code: "history_unavailable"), .rejected(status: 409, code: "history_recovery_changed", message: _):
            true
        default:
            false
        }
    }
}

/// The exact verified boundary reported by a recovery-aware hub.
public struct HubRecoveryPosition: Sendable, Equatable, Codable {
    public let identity: String
    public let generation: UInt64
    public let revision: UInt64

    public init(identity: String, generation: UInt64, revision: UInt64) {
        self.identity = identity
        self.generation = generation
        self.revision = revision
    }

    /// The same recovery identity and generation. A revision advance inside one recovery is new history (an
    /// upload or a deletion landing), never a recovery.
    public func isSameRecovery(as other: HubRecoveryPosition) -> Bool {
        identity == other.identity && generation == other.generation
    }

    /// A fresh read bound to this position may be answered at `served`: the same recovery at this revision or
    /// later, since the hub serves a fresh read at its current head.
    public func admitsFreshRead(servedAt served: HubRecoveryPosition) -> Bool {
        isSameRecovery(as: served) && served.revision >= revision
    }
}

public enum HubHistoryStatus: Sendable, Equatable {
    case legacy
    case managed(HubRecoveryPosition)
}

/// A current authenticated boundary and the earliest live measurement it may admit.
public struct HubInputAcceptance: Sendable, Equatable, Codable {
    public let position: HubRecoveryPosition
    public let recordedAtOrAfter: Date?

    public init(position: HubRecoveryPosition, recordedAtOrAfter: Date? = nil) {
        self.position = position
        self.recordedAtOrAfter = recordedAtOrAfter
    }
}

public struct HubDeletionReceipt: Sendable, Equatable, Decodable {
    public let recoveryID: String
    public let operationID: String
    public let generation: UInt64
    public let revision: UInt64
    public let removed: Int
    public let suppressed: Int
    public let kept: Int

    enum CodingKeys: String, CodingKey {
        case recoveryID = "recovery_id"
        case operationID = "operation_id"
        case generation, revision, removed, suppressed, kept
    }
}

/// The aggregate outcome of a committed input operation, with its original revision.
public struct HubInputReceipt: Sendable, Equatable, Decodable {
    public let recoveryID: String
    public let operationID: String
    public let generation: UInt64
    public let revision: UInt64
    public let received: Int
    public let added: Int
    public let droppedDeleted: Int
    public let breaks: Int

    enum CodingKeys: String, CodingKey {
        case recoveryID = "recovery_id"
        case operationID = "operation_id"
        case droppedDeleted = "dropped_deleted"
        case generation, revision, received, added, breaks
    }
}

/// Binds every request in one managed history read to the validated revision.
public enum HubRecoveryRead {
    @TaskLocal public static var position: HubRecoveryPosition?
    /// Receives the position each managed read is served at, so a cursor continuation can be bound to the
    /// revision its earlier page was served at.
    @TaskLocal public static var served: HubRecoveryServed?
}

/// The position the latest managed history read was served at. A fresh read is served at the hub's current
/// head, which uploads move on; a continuation of it (its cursor) is valid only at that same head.
public final class HubRecoveryServed: Sendable {
    private let latest = Mutex<HubRecoveryPosition?>(nil)

    public init() {}

    public var position: HubRecoveryPosition? { latest.withLock { $0 } }

    public func record(_ position: HubRecoveryPosition) {
        latest.withLock { $0 = position }
    }
}

/// A durable outbox operation supplies its own identity and original admitted generation.
public struct HubRecoveryMutation: Sendable {
    public let position: HubRecoveryPosition
    public let operationID: String

    public init(position: HubRecoveryPosition, operationID: String) {
        self.position = position
        self.operationID = operationID
    }

    @TaskLocal public static var current: HubRecoveryMutation?
}

/// The hub over the pinned HTTPS session (interfaces 2, 4, 5 and 6).
public protocol HubAPI: Sendable {
    func pairingState() async -> PairingState
    func historyStatus() async throws -> HubHistoryStatus
    func managedHistoryKnown() async -> Bool
    func inputAcceptance() async -> HubInputAcceptance?
    /// The pinned protocol to use before submitting an otherwise unbound input batch.
    func inputUploadsUseManagedRecovery() async throws -> Bool
    func deletionReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubDeletionReceipt?
    func inputReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubInputReceipt?
    /// Redeems an invitation; pins `tlsPin` before sending the code and stores the bearer in the Keychain.
    /// A 401 `invitation_invalid` is `HubError.rejected(status: 401, code: "invitation_invalid", message:)`.
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential
    func rotate() async throws -> HubCredential
    /// Revokes the bearer on the hub (401 counts as already revoked) and removes it from the Keychain.
    func revoke() async throws
    /// `POST /v1/ingest/overland`; returns only when the hub replied exactly `{"result":"ok"}`. Each point goes out
    /// under `identity.deviceID(for:)`, part of the idempotency key.
    func ingest(_ points: [Point], identity: UploadIdentity) async throws
    /// Sends stored privacy gaps through the explicit versioned route. An older Hub does not acknowledge them.
    func ingest(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap]) async throws
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage>
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage>
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage>
    /// Returns `n` of `{"deleted": n}`.
    func deleteDay(_ date: LocalDay) async throws -> Int
    func deleteArea(_ circle: ZoneCircle) async throws -> Int
    /// The same, limited to points recorded before `before` (`"before_ms"`, issue #216). Every day or area
    /// deletion to a hub that sent a store mark carries it: an older hub would refuse the unknown member, and a managed hub
    /// neither takes nor needs it. Nil is the plain request.
    func deleteDay(_ date: LocalDay, before: Date?) async throws -> Int
    func deleteArea(_ circle: ZoneCircle, before: Date?) async throws -> Int
    /// `POST /v1/points/delete-keys` (DEC-058, DEC-060): removes and tombstones the keys (`import`, timestamp,
    /// `source`) of an undone import that its own run (`run`, the `trackex_import_run` token) wrote or that the
    /// hub does not hold yet; 1 to 1000 timestamps of one import source, no coordinates.
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply
}

public extension HubAPI {
    func ingest(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap]) async throws {
        guard watchPrivacyGaps.isEmpty else { throw HubError.server(status: 503, code: "watch_privacy_gap_unavailable") }
        try await ingest(points, identity: identity)
    }

    func historyStatus() async throws -> HubHistoryStatus { .legacy }
    func managedHistoryKnown() async -> Bool { false }
    func inputAcceptance() async -> HubInputAcceptance? { nil }
    func inputUploadsUseManagedRecovery() async throws -> Bool { await managedHistoryKnown() }
    func deletionReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubDeletionReceipt? { nil }
    func inputReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubInputReceipt? { nil }
}

/// `{"deleted": n, "kept": m}` of `POST /v1/points/delete-keys`: points removed, and keys left in place because
/// another import run (or a client from before run tokens) wrote them (DEC-060).
public struct DeleteKeysReply: Sendable, Hashable {
    public var deleted: Int
    public var kept: Int

    public init(deleted: Int, kept: Int) {
        self.deleted = deleted
        self.kept = kept
    }
}

/// Whether one history read's own connection got through TLS verification against the pin. A read binds a
/// probe with `HubReach.$current` around its requests; the hub client marks it when a connection made for
/// a request of that read is verified. A read that is still waiting for its first reply with the probe
/// marked did reach the hub, which is therefore slow rather than unreachable. Requests made outside the
/// read (an upload) never see the probe, so they cannot mark it.
public final class HubReach: Sendable {
    @TaskLocal public static var current: HubReach?

    private let reached = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    public var hasReached: Bool { reached.withLock { $0 } }
    public func markReached() { reached.withLock { $0 = true } }
}

extension HubAPI {
    /// A hub that has no cutoff of its own sends the plain request, which removes the whole target.
    public func deleteDay(_ date: LocalDay, before: Date?) async throws -> Int { try await deleteDay(date) }
    public func deleteArea(_ circle: ZoneCircle, before: Date?) async throws -> Int { try await deleteArea(circle) }

    /// `ingest` from the phone install `deviceID`, with no recorded watch installs.
    public func ingest(_ points: [Point], deviceID: String) async throws {
        try await ingest(points, identity: UploadIdentity(install: deviceID))
    }
}
