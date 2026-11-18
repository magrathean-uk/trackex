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
/// last month before the hub's limit, flags that a re-pair is due. At most once a day after a success;
/// after a failure (offline, hub busy) at most once an hour, so a rotation the hub applied but whose reply
/// was lost is retried while the replaced bearer is still honoured (one day).
struct BearerRotation {
    static let successKey = "shell.rotate.lastSuccess"
    static let attemptKey = "shell.rotate.lastAttempt"
    static let interval: TimeInterval = 24 * 3600
    static let retryAfter: TimeInterval = 3600

    let defaults: UserDefaults

    func isDue(now: Date) -> Bool {
        if let attempt = defaults.object(forKey: Self.attemptKey) as? Date,
           attempt <= now, now.timeIntervalSince(attempt) < Self.retryAfter {
            return false
        }
        guard let success = defaults.object(forKey: Self.successKey) as? Date, success <= now else { return true }
        return now.timeIntervalSince(success) >= Self.interval
    }

    func noteAttempt(at now: Date) { defaults.set(now, forKey: Self.attemptKey) }

    func noteSuccess(at now: Date) { defaults.set(now, forKey: Self.successKey) }
}

/// Stands in for `GlowRenderCore` until the map module ships it (M05): draws nothing.
struct NoGlowRenderer: GlowRendering {
    func draw(
        _ tracks: [DayTrack], in context: CGContext, projection: some GlowProjection, clipCircles: [ZoneCircle],
        style: GlowStyle
    ) {}
}

/// The engine's sink: commits through the store, then moves the watchdog's leave circle to the last
/// phone point and reports it as the last fix.
struct RecordingPointSink: PointSink {
    let base: any PointSink
    let watchdog: any Watchdog
    let lastFix: @Sendable (Coordinate) async -> Void
    var recorded: @Sendable (Point) async -> Void = { _ in }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await base.commit(points, origin: origin, endOfStream: endOfStream)
        if receipt.stored > 0, let last = points.last(where: { $0.source == .phone }) {
            await watchdog.didRecord(last)
            await recorded(last)
            await lastFix(last.coordinate)
        }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await base.ackedSeq(installID: installID) }
}

/// Breaks the engine/sink/watchdog construction cycle and keeps only the last phone point's time
/// across relaunches. Coordinates remain in the store and Core Location's monitored region.
@MainActor
final class WatchdogTrackingState {
    private static let key = "trackex.watchdog.lastRecordedAt"
    private let defaults: UserDefaults
    weak var engine: PhoneTrackingEngine?

    init(defaults: UserDefaults) { self.defaults = defaults }

    var lastRecordedAt: Date? { defaults.object(forKey: Self.key) as? Date }
    var isRunning: Bool { engine?.isRunning == true }

    func didRecord(_ point: Point) {
        guard lastRecordedAt.map({ point.timestamp > $0 }) ?? true else { return }
        defaults.set(point.timestamp, forKey: Self.key)
    }

    func restart() { engine?.start(launch: .location) }
}
