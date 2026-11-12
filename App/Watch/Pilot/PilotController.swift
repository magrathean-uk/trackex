import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// The watch pilot (M01): runs `WatchTrackingPolicy` for mechanisms A and B, drives Core Location from its
/// demand, sleeps the GPS inside zones, keeps points in `WatchBatchQueue` until the phone acknowledges them
/// and logs every diagnostics line the pilot report reads (tools/pilot/README.md).
@MainActor
@Observable
final class PilotController {
    static let shared = PilotController()
    static let tickInterval: Duration = .seconds(15)
    static let refreshInterval: TimeInterval = 15 * 60
    /// Pending points that make the watch seal and send a batch without waiting for a flush.
    static let sealThreshold = 100

    let identity: BuildIdentity
    @ObservationIgnored let log: JSONLinesDiagnosticsLog
    @ObservationIgnored let location = WatchLocation()
    @ObservationIgnored let link = WatchLink()
    @ObservationIgnored let notifications = PilotNotifications()
    @ObservationIgnored let stateFile = PilotStateFile(url: PilotPaths.state)
    @ObservationIgnored var queue: WatchBatchQueue?
    @ObservationIgnored var spacing = PointSpacing()
    @ObservationIgnored var ticker: Task<Void, Never>?
    @ObservationIgnored var connectivityTasks: [WKWatchConnectivityRefreshBackgroundTask] = []

    var snapshot: PilotSnapshot
    var pendingPoints = 0
    var unacknowledgedSeqs: [Int] = []
    var lastFix: WatchFix?
    var lastContextAt: Date?
    var lastSendAt: Date?
    var installID: UUID?
    var exportURL: URL?
    var started = false

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        identity = BuildIdentity(
            device: .watch,
            buildNumber: info["CFBundleVersion"] as? String ?? "unknown",
            commit: info["TrackexCommit"] as? String ?? "unknown")
        log = JSONLinesDiagnosticsLog(directory: PilotPaths.diagnostics, identity: identity)
        snapshot = PilotStateFile(url: PilotPaths.state).load() ?? PilotSnapshot()
    }

    var policy: WatchTrackingPolicy { snapshot.policy }

    var appIsActive: Bool { WKApplication.shared().applicationState == .active }

    // MARK: Launch

    /// Once per process, from `applicationDidFinishLaunching` (foreground and background launches alike).
    func start() {
        guard !started else { return }
        started = true
        openQueue()
        wireCallbacks()
        let boot = BootRecord.resolve(stored: snapshot.boot, bootTime: BootRecord.currentBootTime())
        snapshot.boot = boot.record
        record(.launch, [
            "reason": .string(appIsActive ? "foreground" : "background"),
            "app_state": .string(appStateName), "after_restart": .bool(boot.restarted),
            "boot_id": .string(boot.record.id), "mechanism": .string(policy.mode.mechanism),
            "watch_state": .string(policy.state.rawValue)
        ])
        let held = snapshot.heldDemand
        if held == WatchTrackingPolicy.LocationDemand.dormant.name, !boot.restarted {
            record(.session, ["event": .string("dormant_end"), "reason": .string("process_ended")])
        }
        dispatch(.launched(bootID: boot.record.id), reason: "watch_restart")
        if held == WatchTrackingPolicy.LocationDemand.dormant.name, !boot.restarted, policy.locationDemand == .dormant {
            record(.session, ["event": .string("dormant_start"), "reason": .string("relaunch")])
        }
        link.activate()
        startTicker()
        scheduleRefresh()
        Task { await refreshQueueCounts() }
    }

    func becameActive() {
        start()
        location.requestAuthorization()
        notifications.requestAuthorization()
        // A session the background launch could not start begins now that the app is in the foreground.
        location.restartSession()
        dispatch(.tick)
    }

    private func openQueue() {
        do {
            let opened = try WatchBatchQueue(persistence: FileWatchSyncPersistence(url: PilotPaths.sync))
            queue = opened
        } catch {
            record(.alert, ["type": .string("queue_unavailable"), "error": .string("\(error)")])
        }
    }

    private func wireCallbacks() {
        notifications.install()
        notifications.onReArmTapped = { [weak self] in self?.reArmTapped() }
        location.onFix = { [weak self] fix in self?.received(fix) }
        location.onError = { [weak self] code in
            self?.record(.session, ["event": .string("location_error"), "error": .string(code)])
        }
        location.onAuthorization = { [weak self] status in
            self?.record(.session, ["event": .string("authorization"), "status": .string(status)])
        }
        link.onContext = { [weak self] body, atLaunch in self?.receivedContext(body, atLaunch: atLaunch) }
        link.onActivated = { [weak self] in self?.connectivityActivated() }
        link.onTransferFinished = { [weak self] seq, error in self?.transferFinished(seq: seq, error: error) }
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                self?.dispatch(.tick)
            }
        }
    }

    func scheduleRefresh() {
        let date = Date().addingTimeInterval(Self.refreshInterval)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: date, userInfo: nil) { _ in }
    }

    var appStateName: String {
        switch WKApplication.shared().applicationState {
        case .active: "foreground"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }

    // MARK: User actions

    /// One press from the Action button (App Intent) or the complication: B starts full tracking; A arms,
    /// or re-arms after a restart.
    func onePress(_ trigger: PilotTrigger) {
        start()
        switch (policy.mode, policy.state) {
        case (.a, .needsReArm): dispatch(.reArmTapped, trigger: trigger)
        case (.a, _): dispatch(.arm, trigger: trigger)
        case (.b, _): dispatch(.startPressed, trigger: trigger)
        }
    }

    func stopPressed() { dispatch(.stopPressed, trigger: .app, reason: "stopped") }

    /// The re-arm notification's tap (`via` notification), or the Re-arm button in the app.
    func reArmTapped(via: String = "notification") {
        start()
        record(.rearm, ["event": .string("tapped"), "via": .string(via)])
        dispatch(.reArmTapped, reason: "rearm")
    }

    func setMode(_ mode: WatchMode) {
        guard mode != policy.mode else { return }
        dispatch(.configure(mode: mode, staleAfter: policy.staleAfter), reason: "mode_change")
        record(.session, ["event": .string("mode"), "mechanism": .string(mode.mechanism), "set_on": .string("watch")])
    }

    func startPhase(_ phase: Int) {
        snapshot.phase = phase
        record(.session, ["event": .string("phase"), "phase": .int(phase), "mechanism": .string(policy.mode.mechanism)])
        save()
    }

    // MARK: Policy

    func dispatch(_ event: WatchTrackingPolicy.Event, at now: Date = Date(), trigger: PilotTrigger = .auto, reason: String? = nil) {
        let before = snapshot.policy
        let actions = snapshot.policy.handle(event, at: now)
        settle(from: before, actions: actions, trigger: trigger, reason: reason ?? "policy")
    }

    /// Logs what changed, performs the policy's actions and moves Core Location to the new demand.
    func settle(from before: WatchTrackingPolicy, actions: [WatchTrackingPolicy.Action], trigger: PilotTrigger, reason: String) {
        logTransitions(from: before, to: snapshot.policy, trigger: trigger, reason: reason)
        for action in actions { perform(action) }
        location.apply(policy.locationDemand)
        snapshot.heldDemand = policy.locationDemand.name
        if before.state != policy.state { Task { await publishWatchContext() } }
        // A tick that changes nothing is not written, so the state file is not rewritten every few seconds.
        if before != policy || !actions.isEmpty { save() }
    }

    private func perform(_ action: WatchTrackingPolicy.Action) {
        switch action {
        case .flush:
            Task { await flush(reason: "policy") }
        case .postReArmNotification:
            Task {
                let error = await notifications.postReArm()
                var fields: [String: DiagnosticsValue] = ["event": .string("notification_posted")]
                if let error { fields["error"] = .string(error) }
                record(.rearm, fields)
            }
        case .nudge:
            let active = appIsActive
            Task {
                let error = await notifications.nudge(appActive: active)
                var fields: [String: DiagnosticsValue] = ["type": .string("nudge"), "app_state": .string(appStateName)]
                if let error { fields["error"] = .string(error) }
                record(.alert, fields)
            }
        }
    }

    func save() {
        do {
            try stateFile.save(snapshot)
        } catch {
            record(.alert, ["type": .string("state_not_saved"), "error": .string("\(error)")])
        }
    }

    func record(_ kind: DiagnosticsKind, _ fields: [String: DiagnosticsValue]) {
        log.record(DiagnosticsEvent(kind: kind, fields: fields))
    }
}
