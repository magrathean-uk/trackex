import CoreGraphics
import Foundation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient
import TrackexStore
import TrackexTracking

/// The install's stable identifier (`AppEnvironment.installID`, the `device_id` of every upload): a UUID
/// persisted at first launch, independent of pairing.
enum InstallIdentity {
    static let key = "shell.installID"

    static func load(defaults: UserDefaults) -> String {
        if let stored = defaults.string(forKey: key), UUID(uuidString: stored) != nil { return stored }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: key)
        return fresh
    }
}

/// When to refresh the hub bearer (`HubClient.rotate`), which moves the stored expiry forward and, in the
/// last month before the hub's limit, flags that a re-pair is due. At most once every 7 days after a
/// success. A call that got no usable reply (offline, timeout, 5xx, a malformed reply) may have been applied
/// by the hub, which then takes the replaced bearer for one day only, except to repeat the rotation
/// (`HubClient` repeats it by itself when the hub refuses that bearer). The mark is set before the request is
/// sent and cleared by any definite answer, so a call cut off by the process ending counts too: it is
/// retried at every launch, activation, background-session wake and flush, at most every 10 minutes, until
/// one succeeds. After a refusal or another definite answer, at most once an hour. A new pairing counts
/// as a success; removing it clears the record.
struct BearerRotation {
    static let successKey = "shell.rotate.lastSuccess"
    static let attemptKey = "shell.rotate.lastAttempt"
    static let unconfirmedKey = "shell.rotate.unconfirmed"
    static let interval: TimeInterval = 7 * 24 * 3600
    static let retryAfter: TimeInterval = 3600
    static let unconfirmedRetryAfter: TimeInterval = 600

    let defaults: UserDefaults

    var isUnconfirmed: Bool { defaults.bool(forKey: Self.unconfirmedKey) }

    func isDue(now: Date) -> Bool {
        let spacing = isUnconfirmed ? Self.unconfirmedRetryAfter : Self.retryAfter
        if let attempt = defaults.object(forKey: Self.attemptKey) as? Date,
           attempt <= now, now.timeIntervalSince(attempt) < spacing {
            return false
        }
        if isUnconfirmed { return true }
        guard let success = defaults.object(forKey: Self.successKey) as? Date, success <= now else { return true }
        return now.timeIntervalSince(success) >= Self.interval
    }

    func noteAttempt(at now: Date) { defaults.set(now, forKey: Self.attemptKey) }

    func noteSuccess(at now: Date) {
        defaults.set(now, forKey: Self.successKey)
        defaults.removeObject(forKey: Self.unconfirmedKey)
    }

    /// Set before the request is sent: the hub may apply it whatever happens to the reply or the process.
    func noteUnconfirmed() { defaults.set(true, forKey: Self.unconfirmedKey) }

    /// The hub gave a definite answer other than success (refusal, another certificate, no pairing): the
    /// call was not applied, so nothing is left to confirm.
    func noteDefiniteAnswer() { defaults.removeObject(forKey: Self.unconfirmedKey) }

    /// A new pairing carries a fresh bearer.
    func notePaired(at now: Date) {
        defaults.removeObject(forKey: Self.attemptKey)
        noteSuccess(at: now)
    }

    /// The pairing was removed from this phone.
    func forget() {
        for key in [Self.successKey, Self.attemptKey, Self.unconfirmedKey] { defaults.removeObject(forKey: key) }
    }
}

/// Kept on purpose: the tracking engine takes a `GlowRendering` seam, but the phone never draws from it. The map
/// (`MapRoot`) creates `GlowRenderCore` itself, so the engine is given this renderer, which draws nothing.
struct NoGlowRenderer: GlowRendering {
    func draw(
        _ tracks: [DayTrack], in context: CGContext, projection: some GlowProjection, clipCircles: [ZoneCircle],
        style: GlowStyle
    ) {}
}

/// The engine's sink: commits through the store and reports every phone fix the engine hands over. What
/// was actually inserted reaches the watchdog, the last-point record and the map through the engine's
/// `onRecorded` (`AppServices.make`), only for the recording that made it where the watchdog is concerned.
struct RecordingPointSink: PointSink {
    let base: any PointSink
    /// Every phone fix the engine hands over, stored or not (inside an excluded zone nothing is stored).
    var seen: @Sendable (Point) async -> Void = { _ in }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await base.commit(points, origin: origin, endOfStream: endOfStream)
        // A zone-rim or visit marker is not where the phone is, so only a real fix counts as seen.
        if let fix = points.last(where: { $0.source == .phone && !$0.synthetic && $0.event == nil }) { await seen(fix) }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await base.ackedSeq(installID: installID) }

    func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        try await base.raiseFloor(installID: installID, ackedThrough: ackedThrough)
    }
}

/// Breaks the engine/sink/watchdog construction cycle and keeps only the last phone point's time
/// across relaunches. Coordinates remain in the store and Core Location's monitored region; the last
/// recorded phone point itself is kept in memory only (`lastPoint`, nil until this process records one).
@MainActor
final class WatchdogTrackingState {
    private static let key = "trackex.watchdog.lastRecordedAt"
    private let defaults: UserDefaults
    weak var engine: PhoneTrackingEngine?
    private(set) var lastPoint: Point?
    /// Where the phone last was, stored or not; in memory only, and never written anywhere.
    private(set) var lastFix: Point?

    init(defaults: UserDefaults) { self.defaults = defaults }

    func noteFix(_ point: Point) {
        if lastFix.map({ point.timestamp > $0.timestamp }) ?? true { lastFix = point }
    }

    var lastRecordedAt: Date? { defaults.object(forKey: Self.key) as? Date }
    var engineState: WatchdogEngineState { engine?.watchdogState ?? WatchdogEngineState(phase: .idle) }

    func didRecord(_ point: Point) {
        if lastPoint.map({ point.timestamp > $0.timestamp }) ?? true { lastPoint = point }
        guard lastRecordedAt.map({ point.timestamp > $0 }) ?? true else { return }
        defaults.set(point.timestamp, forKey: Self.key)
    }

    func restart(_ cause: EngineRestartCause) -> EngineRestartOutcome { engine?.restart(cause) ?? .blocked }
    func restoreProbedSleep(probe: Int) { engine?.restoreProbedSleep(probe: probe) }
    func settled() async { await engine?.settled() }
    func noteOutside(at time: Date) { engine?.noteOutsideEvidence(at: time) }

    /// The engine's receipt handler: the watchdog and the recency record take only the current recording's
    /// fixes (`PhoneWatchdog.receipts`); the map's last fix takes every one.
    func receipts(
        watchdog: PhoneWatchdog, lastFix: @escaping @Sendable (Coordinate) async -> Void
    ) -> PhoneTrackingEngine.Recorded {
        watchdog.receipts(recency: { [weak self] in self?.didRecord($0) }, anyFix: { fix in Task { await lastFix(fix.coordinate) } })
    }
}

/// Which root the app shows.
enum ShellRoute: Sendable, Equatable {
    case loading
    case onboarding
    case main
}

/// Why the app has no working pairing although it may have had one; shown over the cached map once
/// onboarding was finished.
enum PairingLoss: Sendable, Equatable {
    /// No pairing is stored on this phone (never paired, or removed with "Pair again").
    case notPaired
    /// The hub refused the pairing: it expired or was revoked.
    case expiredOrRevoked
    /// The hub showed a certificate other than the one it was paired with.
    case certificateChanged
}

/// The exported zones file (`docs/api/schemas/zones.schema.json`): `{"zones":[{"lat","lon","radius_m"}]}`.
enum ZonesExport {
    static let maxZones = 100

    enum Failure: Error, Equatable {
        case tooMany(Int)
    }

    private struct Circle: Encodable {
        let lat: Double
        let lon: Double
        let radius_m: Double // swiftlint:disable:this identifier_name
    }

    private struct File: Encodable {
        let zones: [Circle]
    }

    static func data(_ circles: [ZoneCircle]) throws -> Data {
        guard circles.count <= maxZones else { throw Failure.tooMany(circles.count) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(File(zones: circles.map {
            Circle(lat: $0.centre.latitude, lon: $0.centre.longitude, radius_m: $0.radiusMetres)
        }))
    }
}
