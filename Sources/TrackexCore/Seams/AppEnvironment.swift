/// Build identity embedded in Info.plist (`CFBundleVersion`, `TrackexCommit`).
public struct BuildIdentity: Sendable, Hashable {
    public enum Device: String, Sendable, Hashable {
        case phone, watch
    }

    public var device: Device
    public var buildNumber: String
    public var commit: String

    public init(device: Device, buildNumber: String, commit: String) {
        self.device = device
        self.buildNumber = buildNumber
        self.commit = commit
    }
}

/// Everything the iOS shell builds once at launch and passes to every feature entry.
public struct AppEnvironment: Sendable {
    public var build: BuildIdentity
    /// The phone app install's stable identifier (`device_id` of every upload).
    public var installID: String
    public var location: any LocationSampleSource
    public var pointSink: any PointSink
    /// The store's own sink, without the upload flush after every commit (imports flush once per file).
    public var plainPointSink: any PointSink
    public var zoneFilter: any ZoneFiltering
    public var zones: any ZoneStoring
    public var outbox: any Outbox
    public var deletions: any DeletionCoordinator
    public var hub: any HubAPI
    public var history: any HistoryReading
    public var watchdog: any Watchdog
    public var renderer: any GlowRendering
    public var diagnostics: any DiagnosticsLog
    /// Hub route tiles for the all-time map (v1.1); nil draws every route from the history.
    public var routeTiles: (any RouteTileProviding)?

    public init(
        build: BuildIdentity,
        installID: String,
        location: any LocationSampleSource,
        pointSink: any PointSink,
        zoneFilter: any ZoneFiltering,
        zones: any ZoneStoring,
        outbox: any Outbox,
        deletions: any DeletionCoordinator,
        hub: any HubAPI,
        history: any HistoryReading,
        watchdog: any Watchdog,
        renderer: any GlowRendering,
        diagnostics: any DiagnosticsLog,
        plainPointSink: (any PointSink)? = nil,
        routeTiles: (any RouteTileProviding)? = nil
    ) {
        self.build = build
        self.installID = installID
        self.location = location
        self.pointSink = pointSink
        self.plainPointSink = plainPointSink ?? pointSink
        self.zoneFilter = zoneFilter
        self.zones = zones
        self.outbox = outbox
        self.deletions = deletions
        self.hub = hub
        self.history = history
        self.watchdog = watchdog
        self.renderer = renderer
        self.diagnostics = diagnostics
        self.routeTiles = routeTiles
    }
}
