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
