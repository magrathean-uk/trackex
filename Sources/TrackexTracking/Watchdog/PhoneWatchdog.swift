import Foundation
import Synchronization
import TrackexCore

/// Phone-only watchdog (N22): a region exit is classified and decided in one main-actor turn, together
/// with the engine's phase.
///
/// - Asleep in a zone, or draining towards a sleep on an inside candidate (`settling`, possibly asleep):
///   a fresh fix confidently outside wakes the engine at once, whatever the age of the
///   last recorded point or the alert episode. An inside fix is suppressed. A missing, stale or ambiguous
///   fix starts one tentative probe per recovery, which can never alert on its own; only a fix confidently
///   outside the probed zones promotes it, and a promotion that opens another stream gets one fresh grace
///   period. A probe that ends inconclusive returns the engine to the sleep it probed.
/// - Awake or idle: a point at most 120 s old suppresses the exit; otherwise the engine restarts (reopens
///   a running but silent stream, or starts an idle one) and a 60 s grace period starts. During an open
///   stopped episode each such exit retries without a timer or a second alert.
/// - Every exit handled moves the leave circle to the phone (`followExit`), or no later exit would come.
/// - Expiry decides from the recovery, the engine's phase and the last recorded point together: a
///   tentative probe ends inconclusive, a new sleep resting on an inside fix newer than the latest
///   confirmed exit is legitimate, an
///   explicit stop or a new recording abandons it; otherwise the stopped episode opens, with one alert per
///   persisted episode. That alert is scheduled at the exit for the end of the grace period, so it comes
///   although iOS suspended the app (`PhoneWatchdog+Stopped.swift`). Expiry never decides while the engine
///   is settling: it awaits the drain's outcome and re-validates its recovery token. A newer phone fix
///   actually inserted by the current recording ends recovery and the episode. Alert scheduling and removal
///   run in decision order; scheduling re-checks its episode token and recording generation before and after the notification centre call
///   (a stop or a new recording retires it, takes a delivered alert back and closes its episode). The
///   background grant lasts until the alert's notification centre call returns.
/// - Ownership (N22 fix round 2): a recovery and a stopped episode belong to the recording generation they
///   were opened for. Another recording's recovery or episode neither blocks a new recording's exit nor is
///   inherited by it; an episode inherited from an earlier process counts for the current recording. The
///   probe's zones are read from the engine at each decision (`WatchdogEngineState.probeCircles`), and an
///   inconclusive probe restores only the engine probe it started (`restoreSleep(probe)`).
/// - Fail safe (N22 fix round 3, DEC-057): where a decision cannot be re-validated, the watchdog keeps an
///   alert deadline armed. A tentative recovery whose engine probe has ended while the engine is not
///   asleep becomes an ordinary armed deadline. The wait for a settling drain is bounded
///   (`settleSeconds`), and a drain still settling is never `re_slept`. A recording started by a retry, or
///   found running when another recording's expiry fires, gets its own deadline. An episode inherited from
///   an earlier process is adopted by the recording that sees it first; an explicit stop
///   (`trackingStopped()`) closes the episode and takes its alert back, and if the process dies first the
///   next launch does.
@MainActor
public final class PhoneWatchdog: Watchdog {
    /// The freshness bound for a region exit's fix and the recency bound for the last recorded point.
    nonisolated static let freshSeconds: TimeInterval = 120
    nonisolated static let graceSeconds = 60

    struct Recovery {
        var token: Int
        var confirmed: Bool
        /// A promotion or later wake already extended the deadline once.
        var extended = false
        let startedAt: Date
        /// A sleep excuses the recovery only on evidence newer than this: the start, then the latest
        /// confirmed outside exit.
        var baseline: Date
        var generation: Int
        let circle: ZoneCircle
        /// The engine probe a tentative recovery started; its zones are read from the engine at each exit.
        let probe: Int?
    }

    /// Expiry waits for at most this many drain outcomes before it decides on the state it finds.
    nonisolated static let settleRounds = 3
    /// Expiry waits for a settling drain at most this long, well inside the background grant.
    nonisolated static let settleSeconds = 5

    let centre: any WatchdogNotificationCentre
    let settings: any WatchdogSettings
    let log: (any DiagnosticsLog)?
    let clock: @MainActor () -> Date
    let episode: any WatchdogEpisodeStore
    let regionMonitor: (any WatchdogRegionMonitoring)?
    let recentPoint: @MainActor () -> Date?
    let engineState: @MainActor () -> WatchdogEngineState
    let restart: @MainActor (EngineRestartCause) -> EngineRestartOutcome
    let restoreSleep: @MainActor (Int) -> Void
    let noteOutside: @MainActor (Date) -> Void
    let settled: @MainActor () async -> Void
    let wait: @Sendable (Duration) async throws -> Void
    let holdTime: @Sendable (@Sendable () async -> Void) async -> Void
    var armedCircle: ZoneCircle?
    var lastPoint: Point?
    var recovery: Recovery?
    var timers = 0
    var timerTask: Task<Void, Never>?
    var retired = false
    /// Changes whenever the stopped episode opens, closes or changes owner, so a queued alert never
    /// outlives its episode.
    var episodeToken = 0
    /// The recording generation that opened the stopped episode in this process; nil when the episode was
    /// inherited from an earlier process (or is closed).
    var episodeOwner: Int?
    var notifications: Task<Void, Never>?
    /// Moves on with every open and close of the Location episode in this process, so an overlapping older
    /// check can tell a newer one closed or reopened it.
    var locationEpisode = 0
    /// The authorisation the newest Location check was called with, for an older one that resumes after it.
    var newestAuthorization: LocationAuthorization?
    /// The last removal of the Location alert; an add waits for it (`removeLocationAlert`).
    var locationRemoval: Task<Void, Never>?
    /// The current Location authorisation, read again right before and after a Location alert's add; nil
    /// when the shell cannot tell (then only `locationEpisode` decides).
    let currentAuthorization: @MainActor () -> LocationAuthorization?
    /// Stop and exit waits at most this long for a push still waiting on the notification centre before
    /// its final removal (inside the shell's `stopExitSeconds`).
    var stopSettle: Duration = .seconds(2)
    /// The pre-armed silent-tracking alert (`PhoneWatchdog+Silent.swift`).
    var silent = SilentAlertState()
    /// The stopped alert scheduled at an exit (`PhoneWatchdog+Stopped.swift`).
    var stoppedAlert = StoppedAlertState()
    /// Usable fixes received since launch (`usableFixReceived`), so a re-arm can wait for its first one.
    public internal(set) var usableFixes = 0
    /// Told whenever the stopped episode opens or closes, so the shell can badge Settings with a confirmed
    /// runtime stop ("Recording is paused") and take the badge away on recovery.
    public var onStoppedEpisodeChange: (@MainActor (Bool) -> Void)?

    /// True while a confirmed runtime stop's episode is open (it outlives the process).
    public var isStoppedEpisodeOpen: Bool { episode.isStoppedEpisodeOpen() }

    /// Opens or closes the stopped episode and tells the shell.
    func setStoppedEpisode(_ open: Bool) {
        episode.setStoppedEpisodeOpen(open)
        onStoppedEpisodeChange?(open)
    }

    public init(
        centre: any WatchdogNotificationCentre, settings: any WatchdogSettings = DefaultWatchdogSettings(),
        episode: any WatchdogEpisodeStore = InMemoryWatchdogEpisodeStore(),
        regionMonitor: (any WatchdogRegionMonitoring)? = nil,
        recentPoint: @escaping @MainActor () -> Date? = { nil },
        engineState: @escaping @MainActor () -> WatchdogEngineState = { WatchdogEngineState(phase: .idle) },
        restart: @escaping @MainActor (EngineRestartCause) -> EngineRestartOutcome = { _ in .started },
        restoreSleep: @escaping @MainActor (Int) -> Void = { _ in },
        noteOutside: @escaping @MainActor (Date) -> Void = { _ in },
        settled: @escaping @MainActor () async -> Void = {},
        currentAuthorization: @escaping @MainActor () -> LocationAuthorization? = { nil },
        log: (any DiagnosticsLog)? = nil, clock: @escaping @MainActor () -> Date = { Date() },
        wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        holdTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { await $0() }
    ) {
        self.centre = centre
        self.settings = settings
        self.episode = episode
        self.regionMonitor = regionMonitor
        self.recentPoint = recentPoint
        self.engineState = engineState
        self.restart = restart
        self.restoreSleep = restoreSleep
        self.noteOutside = noteOutside
        self.settled = settled
        self.currentAuthorization = currentAuthorization
        self.log = log
        self.clock = clock
        self.wait = wait
        self.holdTime = holdTime
    }

    public func appDidLaunch(authorization: LocationAuthorization) async {
        await checkLocationAccess(authorization, trigger: "launch")
    }

    public func didRecord(_ point: Point) async {
        recordedPhoneFix(point)
    }

    /// A phone fix a commit actually inserted (the engine reports only the current recording's). Ends a
    /// recovery and the stopped episode, then moves the leave circle.
    public func recordedPhoneFix(_ point: Point) {
        // Watch batches, old retries and duplicates cannot re-arm an episode.
        guard !retired, point.source == .phone else { return }
        let previous = [recentPoint(), lastPoint?.timestamp].compactMap { $0 }.max()
        guard previous.map({ point.timestamp > $0 }) ?? true else { return }
        lastPoint = point
        silentAlertFix()
        // Only a fix taken after the recovery began proves recording resumed: a held fix released by a
        // later, excluded input is older and leaves the recovery to its expiry.
        if let recovery, point.timestamp > recovery.startedAt {
            endRecovery()
            record("self_restarted", ["distance_m": .double(WatchdogGeometry.distance(recovery.circle.centre, point.coordinate))])
        }
        // An open episode has an alert to take back; without one, an earlier process may have left it scheduled.
        // A held fix from before the exit that opened it says nothing about recording now and leaves both.
        if episode.isStoppedEpisodeOpen() {
            if let since = stoppedAlert.episodeSince, point.timestamp <= since { return }
            setStoppedEpisode(false)
            episodeOwner = nil
            episodeToken += 1
            removeStoppedAlert()
        } else if recovery == nil {
            withdrawStoppedAlert()
        }
        let radius = currentRadius()
        if let armed = armedCircle, armed.radiusMetres == radius,
           WatchdogGeometry.distance(armed.centre, point.coordinate) < radius * WatchdogDefaults.moveThresholdFraction {
            return
        }
        recenter(point.coordinate)
    }

    /// The engine's receipt handler (`PhoneTrackingEngine.onRecorded`), as the app wires it. Only a fix the
    /// current recording inserted reaches the watchdog and then `recency` (the shell's persisted
    /// last-point time, read back through `recentPoint`); a retired recording's late commit changes
    /// neither. Every inserted fix reaches `anyFix` (the map's last fix).
    public func receipts(
        recency: @escaping @MainActor (Point) -> Void, anyFix: @escaping @MainActor (Point) -> Void = { _ in }
    ) -> PhoneTrackingEngine.Recorded {
        { [weak self] fix, current in
            if current {
                self?.recordedPhoneFix(fix)
                recency(fix)
            }
            anyFix(fix)
        }
    }

    /// Called only by the region monitor, synchronously on the main actor, including after an iOS
    /// background relaunch.
    public func regionDidExit(_ event: WatchdogRegionExit) {
        guard !retired else { return }
        let state = engineState()
        let now = clock()
        guard !state.stopped else {
            record("suppressed", ["reason": .string("stopped")])
            return
        }
        adoptInheritedEpisode(for: state.generation)
        // A recovery belongs to the recording it was started for: an older recording's neither blocks
        // this exit nor carries over.
        if let current = recovery, current.generation != state.generation {
            record("abandoned", [:])
            endRecovery()
        }
        followProbe(state)
        if state.isPossiblyAsleep {
            sleepingExit(event, state: state, now: now)
        } else {
            awakeExit(event, state: state, now: now)
        }
        followExit(event, now: now)
    }

    public func handleTap(_ reason: WatchdogReason) async -> WatchdogAction {
        record("rearm", ["reason": .string(reason.rawValue)])
        switch reason {
        case .locationOff, .locationDowngraded:
            episode.setLocationEpisodeOpen(false)
            locationEpisode += 1
            await removeLocationAlert()
            return .openLocationSettings
        case .notRunningWhileMoving:
            // Tapping retries recording (the shell calls the engine's restart), but only a recorded
            // point ends a failed episode.
            settleTappedRecovery()
            clearStoppedAlert()
            let centre = centre
            enqueueNotification {
                await centre.remove(identifiers: [
                    WatchdogIdentifiers.leaveCircle, WatchdogIdentifiers.stoppedAlert, WatchdogIdentifiers.silentAlert
                ])
            }
            // Recording that resumes arms it again with its next stored fix.
            silent.pushedAt = nil
            silent.maybePending = false
            silent.generation += 1
            await notifications?.value
            return .rearmTracking
        }
    }

    /// An explicit stop (the shell's "Stop and exit"): ends any recovery, closes the stopped episode (so an
    /// alert being scheduled retires itself) and queues the removal of a delivered stopped alert. The shell
    /// awaits the returned task before it exits. The task removes the silent alert at once, then waits (at
    /// most `stopSettle`) for a push still waiting on the notification centre, then removes both alerts
    /// once more, so an add the centre accepted after the first removal cannot outlive the exit. The stop is
    /// persisted until a later episode opens, so if the process dies first, the next launch takes the alert
    /// and the episode back (`appDidLaunch`).
    @discardableResult
    public func trackingStopped() -> Task<Void, Never> {
        endRecovery()
        episode.setStopPending(true)
        if episode.isStoppedEpisodeOpen() { retireEpisode() }
        silent.moving = false
        // The silent alert goes at once, not behind queued scheduling, and the returned task waits for
        // that removal first, so Stop and exit cannot leave it pending behind a held push.
        let silentRemoved = cancelSilentAlert(reason: "stop")
        let centre = centre
        removeStoppedAlert()
        let limit = stopSettle
        return Task { [weak self] in
            await silentRemoved.value
            await self?.notificationsSettled(within: limit)
            await centre.remove(identifiers: [WatchdogIdentifiers.silentAlert, WatchdogIdentifiers.stoppedAlert])
        }
    }

    public func stopForReset() async {
        retired = true
        locationEpisode += 1
        await trackingStopped().value
        await centre.remove(identifiers: [WatchdogIdentifiers.locationAlert, WatchdogIdentifiers.leaveCircle])
    }

    /// `notificationsSettled`, but returns after `limit` whatever is still waiting.
    func notificationsSettled(within limit: Duration) async {
        let once = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            once.set(continuation)
            Task { @MainActor [weak self] in
                await self?.notificationsSettled()
                once.resume()
            }
            Task { @MainActor in
                try? await Task.sleep(for: limit)
                once.resume()
            }
        }
    }

    /// After an explicit stop no later episode opened: any stopped alert and episode left are the stopped
    /// recording's, so they go.
    func reconcileExplicitStop() async {
        guard episode.isStopPending() else { return }
        episode.setStopPending(false)
        if episode.isStoppedEpisodeOpen() { retireEpisode() }
        await removeStoppedAlert().value
    }

    /// Returns once every queued alert scheduling and removal has run.
    func notificationsSettled() async {
        while let tail = notifications {
            await tail.value
            if notifications == tail { break }
        }
    }

    nonisolated static func reason(for authorization: LocationAuthorization) -> WatchdogReason? {
        switch authorization {
        case .denied: .locationOff
        case .whenInUse, .reducedAccuracy: .locationDowngraded
        case .always, .notDetermined: nil
        }
    }

    func currentRadius() -> Double {
        let requested = settings.leaveRadiusMetres() ?? WatchdogDefaults.leaveRadiusMetres
        return min(WatchdogDefaults.maximumRadiusMetres, max(WatchdogDefaults.minimumRadiusMetres, requested))
    }

    func record(_ name: String, _ fields: [String: DiagnosticsValue]) {
        var fields = fields
        fields["watchdog"] = .string(name)
        let kind: DiagnosticsKind = name == "rearm"
            ? .rearm : (["alert", "location_check", "notification", "silent_alert"].contains(name) ? .alert : .wake)
        log?.record(DiagnosticsEvent(time: clock(), kind: kind, fields: fields))
    }
}

/// Resumes a continuation once, from whichever of several tasks gets there first.
final class ResumeOnce: Sendable {
    private let state = Mutex<CheckedContinuation<Void, Never>?>(nil)

    func set(_ continuation: CheckedContinuation<Void, Never>) { state.withLock { $0 = continuation } }

    func resume() { state.withLock { $0.take() }?.resume() }
}
