import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexHubClient
import TrackexTracking
import UIKit

/// Which root the app shows.
enum ShellRoute: Sendable, Equatable {
    case loading
    case onboarding
    case main
}

/// Decides the root: onboarding while unpaired or until its last step (`ImportFeature`) was finished,
/// then the main tabs.
@MainActor @Observable
final class ShellRouter {
    static let finishedKey = "shell.onboardingFinished"

    @ObservationIgnored private let hub: any HubAPI
    @ObservationIgnored nonisolated(unsafe) private let defaults: UserDefaults
    private(set) var pairing: PairingState?
    private(set) var onboardingFinished: Bool

    init(hub: any HubAPI, defaults: UserDefaults) {
        self.hub = hub
        self.defaults = defaults
        onboardingFinished = defaults.bool(forKey: Self.finishedKey)
    }

    var route: ShellRoute {
        switch pairing {
        case nil: .loading
        case .unpaired?: .onboarding
        case .paired?: onboardingFinished ? .main : .onboarding
        }
    }

    var isPaired: Bool {
        if case .paired? = pairing { return true }
        return false
    }

    func refresh() async { pairing = await hub.pairingState() }

    func finishOnboarding() {
        defaults.set(true, forKey: Self.finishedKey)
        onboardingFinished = true
    }
}

/// The app shell built once per process: the `AppEnvironment` for the feature entries, the tracking
/// engine, the watchdog wiring, onboarding state, Settings and Diagnostics. `AppDelegate` starts it
/// from `didFinishLaunching`.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    let identity: BuildIdentity
    @ObservationIgnored let services: AppServices
    @ObservationIgnored let permissions = PermissionRequester()
    @ObservationIgnored let settingsStore: PilotSettingsStore
    @ObservationIgnored private(set) var exitInBackground: ExitInBackground!
    let router: ShellRouter

    private(set) var settings: PilotSettings
    private(set) var outboxStatus: OutboxStatus?
    private(set) var notificationAnswer: PermissionAnswer?
    private(set) var lastFix: Coordinate?
    private(set) var exitArmed = false
    @ObservationIgnored private var statusTask: Task<Void, Never>?

    var environment: AppEnvironment { services.environment }

    private init() {
        // The app cannot run without its store; failing here is the loud outcome.
        // swiftlint:disable:next force_try
        let services = try! AppServices.make { fix in await MainActor.run { AppModel.shared.lastFix = fix } }
        self.services = services
        identity = services.environment.build
        settingsStore = PilotSettingsStore(defaults: .standard)
        settings = settingsStore.current
        router = ShellRouter(hub: services.hub, defaults: .standard)
        let log = services.log
        exitInBackground = ExitInBackground(
            record: { [unowned self] in recordSession("exit_in_background", withFix: true) },
            terminate: {
                log.flush()
                kill(getpid(), SIGKILL)
            })
    }

    /// `didFinishLaunching`, background relaunches included: launches every feature entry, starts the
    /// engine once Location was answered, checks the watchdog and flushes the outbox.
    func launch(reason: LaunchReason) {
        FeatureHost.launchAll(environment)
        if permissions.locationAnswer() != .notAsked { services.engine.start(launch: reason) }
        let watchdog = services.watchdog, location = environment.location, outbox = services.outbox
        Task { await watchdog.appDidLaunch(authorization: location.authorization()) }
        Task { await outbox.flush(trigger: .relaunch) }
        Task { await router.refresh() }
        statusTask = Task { [weak self] in
            for await status in outbox.statusUpdates() {
                guard let self else { return }
                self.outboxStatus = status
            }
        }
    }

    /// Starts recording after onboarding's Location step; does nothing before Location was answered.
    func startTrackingIfAllowed() {
        guard permissions.locationAnswer() != .notAsked else { return }
        services.engine.start(launch: .user)
    }

    func sceneBecameActive() {
        exitInBackground.appDidBecomeActive()
        services.engine.recordWake(.foreground)
        Task {
            await refreshNotificationAnswer()
            await router.refresh()
        }
    }

    func sceneEnteredBackground() { exitInBackground.appDidEnterBackground() }

    /// A watchdog notification tap: re-arms tracking or opens the Location settings.
    func handleNotificationTap(reason raw: String?) async {
        guard let raw, let reason = WatchdogReason(rawValue: raw) else { return }
        switch await services.watchdog.handleTap(reason) {
        case .rearmTracking: startTrackingIfAllowed()
        case .openLocationSettings: PermissionRequester.openSystemSettings()
        }
    }

    func handleBackgroundSession(identifier: String, completion: @escaping @Sendable () -> Void) async -> Bool {
        await services.outbox.handleBackgroundSessionEvents(identifier: identifier, completionHandler: completion)
    }

    // MARK: Onboarding and pairing

    func isPaired() async -> Bool {
        await router.refresh()
        return router.isPaired
    }

    func refreshNotificationAnswer() async { notificationAnswer = await permissions.notificationAnswer() }

    /// Redeems the invitation; nil on success, else the message to show.
    func pair(_ invitation: HubInvitation) async -> String? {
        do {
            _ = try await services.hub.pair(invitation, deviceName: UIDevice.current.name)
        } catch {
            return Self.message(for: error)
        }
        await router.refresh()
        let outbox = services.outbox
        Task { await outbox.flush(trigger: .relaunch) }
        return nil
    }

    func finishOnboarding() { router.finishOnboarding() }

    static func message(for error: any Error) -> String {
        switch error {
        case HubError.pinMismatch: "The hub's certificate does not match the invitation."
        case HubError.unreachable: "The hub cannot be reached. Check that WireGuard is connected."
        case let HubError.rejected(_, code, message): "The hub refused the invitation (\(code)): \(message)"
        default: "Pairing failed: \(error)"
        }
    }

    // MARK: Diagnostics

    func update(_ change: (inout PilotSettings) -> Void) {
        let before = settings.contextSettings
        settings = settingsStore.update(change)
        if settings.contextSettings != before { WatchFeature.settingsChanged() }
    }

    func announcePhase(_ phase: Int) {
        update { $0.phase = phase }
        services.log.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("phase"), "phase": .int(phase), "mechanism": .string(settings.mode.rawValue.uppercased())
        ]))
    }

    func armExitInBackground() {
        exitInBackground.arm()
        exitArmed = true
    }

    func disarmExitInBackground() {
        exitInBackground.disarm()
        exitArmed = false
    }

    /// For the device checks: stops the engine, which ends the background activity session, the
    /// service session and the significant-change and visit monitoring that would relaunch the app, waits
    /// for its last commit, logs and exits. The watchdog's pending leave-circle notification stays.
    func stopRelaunchServicesAndExit() {
        let engine = services.engine, log = services.log
        engine.stop()
        Task {
            await engine.finished()
            recordSession("stop_relaunch_services_exit", withFix: false)
            log.flush()
            exit(0)
        }
    }

    /// The phone's log, then every log file received from the watch, for the share sheet.
    func exportLogs() async throws -> [URL] {
        try await WatchFeature.requestLogs()
        let watchLogs = services.supportDirectory.deletingLastPathComponent()
            .appendingPathComponent("Pilot/watch-logs", isDirectory: true)
        let received = (try? FileManager.default.contentsOfDirectory(at: watchLogs, includingPropertiesForKeys: nil)) ?? []
        return [try services.log.exportFile()] + received.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Writes the zones file `tools/e2e/day-check.sh` reads and returns its URL for the share sheet.
    func exportZones() async throws -> URL {
        let zones = try await environment.zones.zones()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zones.json")
        try ZonesExport.data(zones.map(\.circle)).write(to: url, options: .atomic)
        return url
    }

    private func recordSession(_ event: String, withFix: Bool) {
        var fields: [String: DiagnosticsValue] = ["event": .string(event)]
        if withFix, let fix = lastFix {
            fields["lat"] = .double(fix.latitude)
            fields["lon"] = .double(fix.longitude)
        }
        services.log.record(DiagnosticsEvent(kind: .session, fields: fields))
    }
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
