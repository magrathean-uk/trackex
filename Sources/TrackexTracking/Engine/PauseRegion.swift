import Foundation
import TrackexCore

/// The regions the app monitors, as the diagnostics see them: how many, and the radius of each leave
/// region. Never a centre.
public struct MonitoredRegions: Sendable, Hashable {
    public var count: Int
    /// Radii in metres of the regions that report an exit, ascending.
    public var leaveRadiiMetres: [Double]

    public init(count: Int, leaveRadiiMetres: [Double]) {
        self.count = count
        self.leaveRadiiMetres = leaveRadiiMetres.sorted()
    }

    /// `regions` and `leave_radii_m` (comma separated whole metres) for a diagnostics line.
    var fields: [String: DiagnosticsValue] {
        [
            "regions": .int(count),
            "leave_radii_m": .string(leaveRadiiMetres.map { String(Int($0.rounded())) }.joined(separator: ","))
        ]
    }
}

/// The leave region the engine sets where it pauses (n20). Without a background activity session
/// (DEC-049) a paused app is suspended and may be ended; a region exit relaunches it with no location
/// indicator. One region, replaced on every pause; the shell routes its exit to
/// `PhoneTrackingEngine.pauseRegionDidExit(at:)`.
@MainActor
public protocol PauseRegionMonitoring: AnyObject {
    /// Replaces the pause region with `circle`.
    func monitorPause(_ circle: ZoneCircle)
    /// Stops monitoring the pause region.
    func stopPause()
    /// Every region Core Location monitors for the app right now.
    func monitoredRegions() -> MonitoredRegions
}

/// What `PhoneTrackingEngine.pauseRegionDidExit(at:)` did, logged as the `action` of `wake` `pause_exit`.
enum PauseExitAction: String {
    /// The engine was not running (an iOS relaunch, or a stream that ended) and started.
    case started
    /// The engine was paused: the pause ended and a new update stream opened.
    case resumed
    /// The engine sleeps in a zone; the zone monitor wakes it.
    case zoneSleep = "zone_sleep"
    /// The engine was running and moving: nothing to do.
    case running
}

/// The engine's pause-region bookkeeping: when the pipeline pauses (the source reports stationary) it
/// sets a `radiusMetres` leave region at the latest fix the engine saw, recorded or not (usable accuracy
/// preferred), once per pause; a pause before any fix sets it at the first fix that follows. A usable
/// fix is dropped once a newer fix lies more than `radiusMetres` from it. Core Location reports an
/// update's stationary flag before its fix, so a region set on the stationary event is re-centred once on
/// the next fix of the same pause. It logs `session` `pause_region` (with `recentred` on the re-centre)
/// with the monitored region count and leave radii, never a centre, or `pause_region_skipped` when there
/// is no fix yet.
@MainActor
struct PauseRegionKeeper {
    static let radiusMetres: Double = 150

    let monitor: (any PauseRegionMonitoring)?
    private var latestFix: Coordinate?
    private var latestUsableFix: Coordinate?
    private var latestSampleTime: Date?
    /// The region is set for the current pause.
    private var armed = false
    /// The region was set on the stationary event: the next fix of the pause re-centres it once.
    private var recentrePending = false
    /// The reason of this process's first launch, and whether a pause exit was logged since.
    private var firstLaunch: LaunchReason?
    private var exitLogged = false

    init(monitor: (any PauseRegionMonitoring)?) { self.monitor = monitor }

    mutating func note(_ event: LocationEvent) {
        guard let sample = currentSample(in: event) else { return }
        latestSampleTime = sample.timestamp
        let coordinate = Coordinate(latitude: sample.latitude, longitude: sample.longitude)
        latestFix = coordinate
        if let usable = latestUsableFix, WatchdogGeometry.distance(usable, coordinate) > Self.radiusMetres {
            latestUsableFix = nil
        }
        if TrackingPipeline.isUsable(sample) { latestUsableFix = coordinate }
    }

    private func currentSample(in event: LocationEvent) -> LocationSample? {
        guard case .sample(let sample) = event, sample.horizontalAccuracy >= 0,
              latestSampleTime.map({ sample.timestamp >= $0 }) ?? true else { return nil }
        return sample
    }

    mutating func noteLaunch(_ reason: LaunchReason) {
        if firstLaunch == nil { firstLaunch = reason }
    }

    /// A region exit's fix is where the phone is now: the next pause centres there.
    mutating func noteExit(at coordinate: Coordinate?) {
        guard let coordinate else { return }
        latestFix = coordinate
        latestUsableFix = coordinate
    }

    /// The pause ended without a `stationary(false)`: the next pause sets a new region.
    mutating func reset() {
        armed = false
        recentrePending = false
    }

    /// Called after every `event`; `paused` is true when the pipeline was not stationary before it.
    mutating func update(_ event: LocationEvent, stationary: Bool, paused: Bool, at time: Date) -> DiagnosticsEvent? {
        guard stationary else {
            reset()
            return nil
        }
        guard let monitor else { return nil }
        let isFix = currentSample(in: event) != nil
        let recentre = armed && recentrePending && isFix
        guard !armed || recentre else { return nil }
        guard let centre = latestUsableFix ?? latestFix else {
            guard paused else { return nil }
            var line = TrackingPipeline.session("pause_region_skipped", at: time)
            line.fields["reason"] = .string("no_fix")
            return line
        }
        monitor.monitorPause(ZoneCircle(centre: centre, radiusMetres: Self.radiusMetres))
        recentrePending = !armed && !isFix
        armed = true
        var line = TrackingPipeline.session("pause_region", at: time)
        line.fields["radius_m"] = .double(Self.radiusMetres)
        line.fields["recentred"] = .bool(recentre)
        line.fields.merge(monitor.monitoredRegions().fields) { $1 }
        return line
    }

    /// `regions` and `leave_radii_m` for the `launch` line; empty without a monitor.
    func regionFields() -> [String: DiagnosticsValue] { monitor?.monitoredRegions().fields ?? [:] }

    /// `wake` `pause_exit` with the `action`; `relaunched` is true for the first exit in a process that
    /// Core Location launched (the launch options' location key), where the shell has already started the
    /// engine, so `action` reads `running`.
    mutating func exitLine(_ action: PauseExitAction, at time: Date) -> DiagnosticsEvent {
        var line = TrackingPipeline.wake(.pauseExit, at: time)
        line.fields["action"] = .string(action.rawValue)
        line.fields["relaunched"] = .bool(firstLaunch == .location && !exitLogged)
        exitLogged = true
        return line
    }
}
