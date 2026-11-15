import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Watch tracking (M04): runs `WatchTrackingPolicy` under mechanism A or B as the watch-mode switch sets it,
/// with the staleness threshold from the phone's context. Full tracking is the 10 m tier through
/// `WatchLocation` (no workout session); kept points pass `PointSpacing`, then `ZoneFilter`, and are persisted
/// in `WatchBatchQueue` until the phone acknowledges their batch, with no in-memory cap. Inside a zone the
/// GPS sleeps and it wakes on leaving; when the heartbeat returns, tracking stops by itself and flushes.
/// The app entry starts this tracker on every launch.
@MainActor
@Observable
final class WatchTracker {
    static let shared = WatchTracker()
    static let tickInterval: Duration = .seconds(15)
    static let refreshInterval: TimeInterval = 15 * 60
    /// Pending points that make the watch seal and send a batch without waiting for a flush.
    static let sealThreshold = 100

    @ObservationIgnored let log: JSONLinesDiagnosticsLog
    @ObservationIgnored let location = WatchLocation()
    @ObservationIgnored let motion = WatchMotionMonitor()
    @ObservationIgnored let link = WatchLink()
    @ObservationIgnored let notifications = PilotNotifications()
    @ObservationIgnored let stateFile = TrackerStateFile(url: TrackerPaths.state)
    @ObservationIgnored let filter: any ZoneFiltering = ZoneFilter()
    @ObservationIgnored var queue: WatchBatchQueue?
    @ObservationIgnored var queueOpenFailing = false
    /// Filter input not yet in the queue, in order, replayed from the saved filter state by the next point,
    /// stretch end or flush item. No cap: nothing is dropped while the queue cannot be written.
    @ObservationIgnored var unpersisted: [FilterInput] = []
    @ObservationIgnored var persistFailing = false
    @ObservationIgnored var spacing = PointSpacing()
    @ObservationIgnored var ticker: Task<Void, Never>?
    @ObservationIgnored var connectivityTasks: [WKWatchConnectivityRefreshBackgroundTask] = []
    /// Point and flush work runs one item at a time, in order, so the filter state saved always matches
    /// the points already in the queue.
    @ObservationIgnored var chain: Task<Void, Never>?
    @ObservationIgnored var postingReArm = false
    @ObservationIgnored var probeID: UUID?
    @ObservationIgnored var lastProbeStarted: Date?
    @ObservationIgnored var pendingLogExports: Set<String> = []

    var logExportStatus: String?

    var snapshot: TrackerSnapshot
    var pendingPoints = 0
    var unacknowledgedSeqs: [Int] = []
    var lastFix: WatchFix?
    var started = false

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let identity = BuildIdentity(
            device: .watch,
            buildNumber: info["CFBundleVersion"] as? String ?? "unknown",
            commit: info["TrackexCommit"] as? String ?? "unknown")
        log = JSONLinesDiagnosticsLog(directory: TrackerPaths.diagnostics, identity: identity)
        snapshot = TrackerStateFile(url: TrackerPaths.state).load() ?? TrackerSnapshot()
    }

    var policy: WatchTrackingPolicy { snapshot.policy }

    var appIsActive: Bool { WKApplication.shared().applicationState == .active }

    // MARK: Launch

    /// Once per process, from `applicationDidFinishLaunching` (foreground and background launches alike), so
    /// the first run after a restart sets `needs-re-arm` without the app being opened.
    func start() {
        guard !started else { return }
        started = true
        _ = openedQueue()
        wireCallbacks()
        if policy.mode == .a && policy.state != .idle && policy.state != .stopped && policy.state != .needsReArm { motion.start() }
        let boot = BootRecord.resolve(stored: snapshot.boot, bootTime: BootRecord.currentBootTime())
        snapshot.boot = boot.record
        record(.launch, [
            "reason": .string(appIsActive ? "foreground" : "background"), "after_restart": .bool(boot.restarted),
            "boot_id": .string(boot.record.id), "mechanism": .string(policy.mode.mechanism),
            "watch_state": .string(policy.state.rawValue)
        ])
        dispatch(.launched(bootID: boot.record.id), reason: "watch_restart")
        postOwedReArmNotification()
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

    /// The persistent queue; while it is not open, every call tries to open it again. Only the first failure
    /// of an outage is logged.
    func openedQueue() -> WatchBatchQueue? {
        if let queue { return queue }
        do {
            queue = try WatchBatchQueue(persistence: FileWatchSyncPersistence(url: TrackerPaths.sync))
            if queueOpenFailing { record(.session, ["event": .string("queue_opened_after_retry")]) }
            queueOpenFailing = false
        } catch {
            if !queueOpenFailing { record(.alert, ["type": .string("queue_unavailable"), "error": .string("\(error)")]) }
            queueOpenFailing = true
        }
        return queue
    }

    private func wireCallbacks() {
        notifications.install()
        notifications.onReArmTapped = { [weak self] in self?.reArmTapped() }
        motion.onMoving = { [weak self] in self?.moving(signal: "activity") }
        location.onFix = { [weak self] fix in self?.received(fix) }
        location.onError = { [weak self] code in
            self?.record(.session, ["event": .string("location_error"), "error": .string(code)])
        }
        link.onContext = { [weak self] body, atLaunch in self?.receivedContext(body, atLaunch: atLaunch) }
        link.onActivated = { [weak self] in self?.connectivityActivated() }
        link.onTransferFinished = { [weak self] seq, error in self?.transferFinished(seq: seq, error: error) }
        link.onLogRequest = { [weak self] id in self?.exportLogs(requestID: id) }
        link.onLogTransferFinished = { [weak self] id, error in
            guard let self else { return }
            if let error {
                self.pendingLogExports.insert(id)
                self.logExportStatus = "Transfer failed. Retry Export logs."
                self.record(.transfer, ["direction": .string("log_failed"), "error": .string(error)])
            } else {
                self.logExportStatus = "Logs sent to phone"
            }
        }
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

    // MARK: Policy

    func dispatch(_ event: WatchTrackingPolicy.Event, at now: Date = Date(), reason: String = "policy") {
        let before = snapshot.policy
        let actions = snapshot.policy.handle(event, at: now)
        if before.mode == .a, before.state == .full, snapshot.policy.state == .dormant,
           snapshot.policy.phoneAbsent, actions.contains(.flush) {
            record(.session, ["event": .string("still")])
        }
        settle(from: before, actions: actions, reason: reason)
        if event == .tick { probeIfNeeded(at: now) }
    }

    func moving(signal: String) {
        let now = Date()
        if policy.mode == .a, policy.isPhoneAbsent(at: now) {
            record(.session, ["event": .string("moving"), "signal": .string(signal)])
        }
        dispatch(.moving, at: now)
    }

    /// Logs a state change, performs the policy's actions, ends a tracking stretch (the filter releases its
    /// held point before the flush) and moves Core Location to the new demand.
    func settle(from before: WatchTrackingPolicy, actions: [WatchTrackingPolicy.Action], reason: String) {
        if before.state != policy.state {
            record(.session, [
                "event": .string("state"), "from": .string(before.state.rawValue), "to": .string(policy.state.rawValue),
                "mechanism": .string(policy.mode.mechanism), "reason": .string(reason)
            ])
        }
        let stretchEnded = before.isTracking && !policy.isTracking
        if !before.isTracking, policy.isTracking { spacing.reset() }
        for action in actions { perform(action) }
        snapshot.reArm.follow(policy.state)
        location.apply(policy.locationDemand)
        if stretchEnded || actions.contains(.flush) {
            enqueue { tracker in
                if stretchEnded { await tracker.finishStretch() }
                await tracker.flush(reason: reason)
            }
        } else if before.state != policy.state {
            Task { await publishWatchContext() }
        }
        // A tick that changes nothing is not written, so the state file is not rewritten every few seconds.
        if before != policy || !actions.isEmpty { save() }
    }

    private func perform(_ action: WatchTrackingPolicy.Action) {
        switch action {
        case .flush:
            break // handled in `settle`, after the stretch's held point is released
        case .postReArmNotification:
            snapshot.reArm.begin()
            record(.rearm, ["event": .string("needs_rearm")])
            postOwedReArmNotification()
        case .nudge:
            nudge()
        }
    }

    /// Runs `work` after every earlier point or flush item.
    func enqueue(_ work: @escaping @MainActor (WatchTracker) async -> Void) {
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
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
