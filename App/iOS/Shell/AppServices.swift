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

/// Stands in for `HistoryStore` until the history module ships it (M05): every read fails as
/// unreachable, so a feature shows its offline state instead of data.
struct UnavailableHistory: HistoryReading {
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw HubError.unreachable }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw HubError.unreachable }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw HubError.unreachable }
    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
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

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let receipt = try await base.commit(points, origin: origin, endOfStream: endOfStream)
        if let last = points.last(where: { $0.source == .phone }) {
            await watchdog.didRecord(last)
            await lastFix(last.coordinate)
        }
        return receipt
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await base.ackedSeq(installID: installID) }
}
