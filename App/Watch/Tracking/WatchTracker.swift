import Foundation
import Observation
import TrackexCore
import TrackexDiagnostics
import TrackexWatchSync
import WatchKit

/// Watch tracking (M04): runs `WatchTrackingPolicy` (the watch takes over by itself),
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

    @ObservationIgnored var log: JSONLinesDiagnosticsLog
    @ObservationIgnored var eraseTask: (UUID, Task<WatchErase.Receipt?, Never>)?
    @ObservationIgnored var eraseCheckpoint: WatchEraseCheckpoint?
    var erasing = false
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
    /// A write failed and `unpersisted` holds accepted inputs only in memory; observed by the status caption.
    var persistFailing = false
    /// A tick queued a retry of `unpersisted` that has not run yet.
    @ObservationIgnored var persistRetryQueued = false
    @ObservationIgnored var spacing = PointSpacing()
    @ObservationIgnored var ticker: Task<Void, Never>?
    @ObservationIgnored var connectivityTasks: [WKWatchConnectivityRefreshBackgroundTask] = []
    /// Point and flush work runs one item at a time, in order, so the filter state saved always matches
    /// the points already in the queue.
    @ObservationIgnored var chain: Task<Void, Never>?
    @ObservationIgnored var postingReArm = false
    @ObservationIgnored var reArmNotice: Task<Void, Never>?
    @ObservationIgnored var pendingLogExports: Set<String> = []
    /// Throttles the context republish and the resends a phone context triggers (DEC-056).
    @ObservationIgnored var syncThrottle = WatchSyncThrottle()
    /// Wakes the policy when the presence ping's wait is over.
    @ObservationIgnored var presenceTimer: Task<Void, Never>?
    /// The presence ping asked for before WatchConnectivity activated; it goes out at activation.
    @ObservationIgnored var unsentPing: PresencePing?
    @ObservationIgnored var fixSummary = FixSummary()
    /// How the current press reached the app (`action_button`, `complication`, `app`), for `tracking_start`.
    @ObservationIgnored var deadManScheduled: Date?
    @ObservationIgnored var deadManCleared = false
    @ObservationIgnored var recordingCheckUpdate: Task<Void, Never>?
    /// The state file exists but could not be read at launch: saving waits until it has been read.
    @ObservationIgnored var stateLoadPending = false
    /// Every fix arrives here; only the screens' own fields are observed. Cleared when the location session
    /// stops, so it is where the watch is while a session runs (a still watch gets no new fixes).
    @ObservationIgnored var lastFix: WatchFix?
    /// Told how many batches the phone's acknowledgement deleted, when that is more than none: the one source
    /// of the status screen's handover time.
    @ObservationIgnored var onReceipt: (@MainActor (Int) -> Void)?

    var logExportStatus: String?

    var snapshot: TrackerSnapshot
    var pendingPoints = 0
    var unacknowledgedSeqs: [Int] = []
    /// Points the phone has not acknowledged yet, pending or in sent batches.
    var unacknowledgedPoints = 0
    var locationAccess = LocationAccess.unknown
    /// The watch notification permission; nil until first read.
    var notificationAccess: NotificationAccess?
    var started = false
    var startedInForeground = false  // this process has been active, so its location session could start (`needsOpening`)

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let identity = BuildIdentity(
            device: .watch,
            buildNumber: info["CFBundleVersion"] as? String ?? "unknown",
            commit: info["TrackexCommit"] as? String ?? "unknown")
        log = JSONLinesDiagnosticsLog(directory: TrackerPaths.diagnostics, identity: identity)
        switch TrackerStateFile(url: TrackerPaths.state).load() {
        case let .loaded(stored):
            snapshot = stored
        case .missing:
            snapshot = TrackerSnapshot()
        case let .unreadable(error):
            snapshot = TrackerSnapshot()
            stateLoadPending = true
            record(.alert, ["type": .string("state_unreadable"), "error": .string(error)])
        case let .setAside(error, movedTo):
            snapshot = TrackerSnapshot()
            record(.alert, [
                "type": .string("state_set_aside"), "error": .string(error), "file": .string(movedTo.lastPathComponent)
            ])
        }
    }

    var policy: WatchTrackingPolicy { snapshot.policy }

    /// The boot this process runs in, as mirrored for the complication.
    var bootTime: TimeInterval? { snapshot.boot?.bootTime }

    var appIsActive: Bool { WKApplication.shared().applicationState == .active }

    // MARK: Launch

    /// Once per process, from `applicationDidFinishLaunching` (foreground and background launches alike), so
    /// the first run after a restart sets `needs-re-arm` without the app being opened.
    func start() {
        guard !started, prepareForLaunch() else { return }
        started = true
        wireCallbacks()
        if let request = eraseCheckpoint?.pending {
            link.activate()
            Task { _ = await link.erase(request) }
            return
        }
        _ = openedQueue()
        resume(reason: appIsActive ? "foreground" : "background")
        link.activate()
        startTicker()
        scheduleRefresh()
        Task { await refreshQueueCounts() }
    }

    /// The launch steps that depend on the stored state: at launch, and again once a state file that could not
    /// be read at launch has been read.
    private func resume(reason: String) {
        if policy.state != .idle && policy.state != .stopped && policy.state != .needsReArm { motion.start() }
        let boot = BootRecord.resolve(stored: snapshot.boot, bootTime: BootRecord.currentBootTime())
        snapshot.boot = boot.record
        BootMirror.write(boot.record)
        record(.launch, [
            "reason": .string(reason), "after_restart": .bool(boot.restarted),
            "boot_id": .string(boot.record.id), "mechanism": .string(PilotLog.mechanism),
            "watch_state": .string(policy.state.rawValue)
        ])
        dispatch(.launched(bootID: boot.record.id), reason: "watch_restart")
        // A wait saved by an earlier process: its ping goes out again at activation (an undelivered copy is
        // cancelled first; a delivered one is answered twice, and the second answer is ignored) and the wait
        // keeps its deadline.
        if policy.isTakeoverPending, presenceTimer == nil {
            unsentPing = policy.activePing
            startPresenceTimer()
        }
        // An older build may have posted an unscoped alert, or counted a recording check.
        if policy.state == .needsReArm, snapshot.reArm.notificationID == nil {
            snapshot.reArm.begin()
            save()
        }
        postOwedReArmNotification()
        noteDeadManAtLaunch()
        locationAccessChanged()
        refreshNotificationAccess()
        // A zone sleep stored by an earlier build may point at a zone the phone no longer sends (the removed
        // pilot test zone): leave it now rather than at the next zone change.
        zonesChanged()
    }

    /// Reads a state file that could not be read at launch (before the first unlock); once read, it replaces
    /// the fresh state and the launch steps run again.
    func retryStateLoad() {
        guard stateLoadPending else { return }
        switch stateFile.load() {
        case .unreadable:
            return
        case let .loaded(stored):
            stateLoadPending = false
            snapshot = stored
            record(.session, ["event": .string("state_loaded_after_retry")])
            resume(reason: "state_loaded")
        case .missing, .setAside:
            stateLoadPending = false
            save()
        }
    }

    func becameActive() {
        if started, let request = eraseCheckpoint?.pending {
            Task { _ = await link.erase(request) }
            return
        }
        start()
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        locationAccessChanged()
        refreshNotificationAccess()
        startForegroundSession()
    }

    /// The persistent queue; while it is not open, every call tries to open it again. Only the first failure
    /// of an outage is logged.
    func openedQueue() -> WatchBatchQueue? {
        guard !erasing else { return nil }
        if let queue { return queue }
        do {
            let opened = try WatchBatchQueue(persistence: FileWatchSyncPersistence(url: TrackerPaths.sync))
            queue = opened
            // A restart between the queue's write and the state file's keeps the queue's filter state (issue 80);
            // a held fix an older build saved after a rollback (later than the queue's checkpoint) stays.
            let resolved = StoredFilterState(opened.openedFilterState(orStored: snapshot.filterState.state))
            if resolved != snapshot.filterState { snapshot.filterState = resolved; save() }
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
        notifications.onReArmTapped = { [weak self] episodeID in
            guard let self, self.snapshot.reArm.notificationID == episodeID, self.policy.state == .needsReArm else { return }
            self.reArmTapped()
        }
        motion.onMoving = { [weak self] in self?.moving(signal: "activity") }
        motion.onStill = { [weak self] in self?.dispatch(.stoppedMoving, reason: "still") }
        location.onFix = { [weak self] fix in self?.received(fix) }
        location.onAuthorization = { [weak self] _ in self?.locationAccessChanged() }
        location.onError = { [weak self] code in
            self?.record(.session, ["event": .string("location_error"), "error": .string(code)])
        }
        link.onContext = { [weak self] body, atLaunch in self?.receivedContext(body, atLaunch: atLaunch) }
        link.onErase = { [weak self] request in await self?.erase(request) }
        link.onEraseFinished = { [weak self] in self?.completeConnectivityTasksIfIdle() }
        link.onActivated = { [weak self] in self?.connectivityActivated() }
        link.onTransferFinished = { [weak self] seq, error in self?.transferFinished(seq: seq, error: error) }
        link.onPingDelivered = { [weak self] ping in self?.pingDelivered(ping) }
        link.onPingMessageFailed = { [weak self] ping, error in self?.pingMessageFailed(ping, error: error) }
        link.onPresenceAnswer = { [weak self] answer in self?.receivedAnswer(answer) }
        link.onLogRequest = { [weak self] id in self?.exportLogs(requestID: id) }
        link.onLogTransferFinished = { [weak self] id, error in
            guard let self else { return }
            if let error {
                self.pendingLogExports.insert(id)
                self.logExportStatus = "Transfer failed. Try Export Logs again."
                self.record(.transfer, ["direction": .string("log_failed"), "error": .string(error)])
            } else {
                self.logExportStatus = "Logs sent to phone"
            }
        }
    }

    func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                self?.tick()
            }
        }
    }

    /// Every tick: a recent walk counts as movement again while dormant (Core Motion reports only changes, so
    /// a walk that began while the phone was present would otherwise never count; the policy bounds how long
    /// a report counts), then the heartbeat is evaluated, the fix summary written when due, points a failed
    /// write left behind written again, a missing session followed up and the dead-man notification pushed forward.
    func tick(at now: Date = Date()) {
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        retryStateLoad()
        if isArmed, policy.countsActivity(reportedAt: motion.lastMovingAt, at: now) { dispatch(.moving, at: now) }
        dispatch(.tick, at: now)
        if fixSummary.isDue(at: now) { flushFixSummary(at: now) }
        retryUnpersisted()
        removeFalseDeadMan()
        followMissingSession()
        refreshDeadMan(at: now)
    }

    func scheduleRefresh() {
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        let date = Date().addingTimeInterval(Self.refreshInterval)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: date, userInfo: nil) { _ in }
    }

    // MARK: Policy

    /// The policy is changed on a copy and stored only when it changed, so a tick that changes nothing does not
    /// touch the observed snapshot.
    func dispatch(_ event: WatchTrackingPolicy.Event, at now: Date = Date(), reason: String = "policy") {
        guard !erasing, eraseCheckpoint?.isPending != true else { return }
        let before = snapshot.policy
        var updated = before
        let actions = updated.handle(event, at: now)
        if updated != before { snapshot.policy = updated }
        if before.state == .full, policy.state == .dormant, policy.phoneAbsent, actions.contains(.flush) {
            // GPS showed no movement for the stillness interval: an earlier activity report no longer counts.
            motion.clearMoving()
            record(.session, ["event": .string("still")])
        }
        settle(from: before, actions: actions, reason: reason)
    }

    /// Logs a state change, performs the policy's actions, ends a tracking stretch (the filter releases its
    /// held point before the flush) and moves Core Location to the new demand.
    func settle(from before: WatchTrackingPolicy, actions: [WatchTrackingPolicy.Action], reason: String) {
        if before.state != policy.state {
            record(.session, [
                "event": .string("state"), "from": .string(before.state.rawValue), "to": .string(policy.state.rawValue),
                "mechanism": .string(PilotLog.mechanism), "reason": .string(reason)
            ])
        }
        logSessionTransitions(from: before, reason: reason)
        presenceResolved(from: before, reason: reason)
        let stretchEnded = before.isTracking && !policy.isTracking
        if !before.isTracking, policy.isTracking { stretchStarted() }
        for action in actions { perform(action) }
        followReArm(from: before)
        refreshDeadMan()
        followDemand(from: before)
        if before.state != policy.state, !isArmed { motion.stop() }  // Stop and Re-arm end it; arming starts it again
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
}

extension WatchTracker {
    /// Runs `work` after every earlier point or flush item.
    func enqueue(_ work: @escaping @MainActor (WatchTracker) async -> Void) {
        guard !erasing else { return }
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            guard let self, !self.erasing else { return }
            await work(self)
        }
    }

    func save() {
        // A state file that could not be read yet must not be written over with a fresh state.
        guard !erasing, !stateLoadPending else { return }
        do {
            try stateFile.save(snapshot)
        } catch {
            record(.alert, ["type": .string("state_not_saved"), "error": .string("\(error)")])
        }
    }

    func record(_ kind: DiagnosticsKind, _ fields: [String: DiagnosticsValue]) {
        guard !erasing else { return }
        log.record(DiagnosticsEvent(kind: kind, fields: fields))
    }
}

/// The parts of `settle` that follow a policy change.
extension WatchTracker {
    func moving(signal: String) {
        let now = Date()
        if policy.isPhoneAbsent(at: now) {
            record(.session, ["event": .string("moving"), "signal": .string(signal)])
        }
        dispatch(.moving, at: now)
    }

    private func perform(_ action: WatchTrackingPolicy.Action) {
        switch action {
        case .flush:
            break // handled in `settle`, after the stretch's held point is released
        case .postReArmNotification:
            snapshot.reArm.begin()
            record(.rearm, ["event": .string("needs_rearm")])
            postOwedReArmNotification()
        case .sendPresencePing:
            sendPresencePing()
        }
    }

    private func stretchStarted() {
        spacing.reset()
    }

    /// A summary holds one demand: it is written at the change, even when no further fix arrives. The location
    /// layer then follows the new demand; when it stops, the last fix no longer says where the watch is.
    private func followDemand(from before: WatchTrackingPolicy) {
        if before.locationDemand != policy.locationDemand {
            flushFixSummary(at: Date())
            if policy.locationDemand == .none { lastFix = nil }
        }
        location.apply(policy.locationDemand)
    }
}
