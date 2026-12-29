import Foundation
import TrackexCore

/// The phone tracking engine v2 (M03-T04): runs a `LocationSampleSource` through `TrackingPipeline`
/// and commits everything it keeps, markers included, through `PointSink` as the `.phone` stream.
///
/// Ownership (N22). The engine runs on the main actor and is the one owner of tracking transitions. Its
/// `Phase` is `idle`, `streaming` (one open stream), `draining` (a sealed stream whose buffered events are
/// still being consumed, with the disposition that follows) or `sleeping` (inside zones, with the exact
/// zone records and the time of the fix that put it there). Each recording has a generation; each stream
/// and each sleep is an object whose identity is its token. Every task re-checks its token after each
/// suspension, so a retired stream, sleep, zone observation or commit never changes the current one. The
/// same holds for steps that arrive later from outside (N22 fix round 2): an unheard event acts only for
/// the relay epoch it observed, a watchdog probe only by its number, and the watchdog waits for a drain to
/// settle (`settled()`, cancellable) before it decides on its outcome. Where a step cannot re-validate,
/// it takes the path that keeps a stream open (DEC-057): a fix nobody heard during a drain is re-checked
/// against the candidate the drain ends with before it sleeps.
///
/// - Launch: `start(launch:)` logs `launch` with its `reason` and `cause`, and from idle creates the
///   sessions and the first stream synchronously (as Apple requires inside a relaunch). It is idempotent
///   while recording. After an explicit `stop`, only a `.user` start (or `restart(.tap)`) records again
///   in this process: automatic starts are blocked.
/// - Evidence: sleep evidence only moves forward. A usable fix no newer than the newest one the recording
///   has seen (or the watchdog's newest outside fix) neither makes nor clears a candidate.
/// - Restart: `restart(_:)` seals the current stream and opens a replacement once its buffer is drained,
///   wakes a zone sleep, or starts from idle. The consumer processes every event already buffered, in
///   order, before the replacement opens; only `stop` discards them.
/// - Outage: a stream that ends on its own makes the engine idle (`ended`), so the shell's foreground
///   check and the watchdog start it again. The sessions stay registered meanwhile; only `stop` ends them.
/// - Markers: a still period gives one `arrived` and one `left` marker (see `TrackingPipeline`); the open
///   stay is persisted through `EngineStateStoring`.
/// - Zones: `ZoneStoring.updates()` is the only zone source, observed once at a time (`openZoneObservation`):
///   opened with the engine, replaced when a recording starts, whose events wait for its first snapshot, and kept
///   after it, so a zone saved while idle also scrubs the saved journal and stay (`noteJournalZones`). A usable
///   fix inside a zone makes a sleep candidate and seals the stream;
///   a newer usable outside fix in the buffered tail clears it, and an edit of a member record during the
///   drain invalidates it. After the drain the engine sleeps only if the candidate still matches the
///   latest snapshot (`zone` `enter`), else it opens a new stream. While asleep, the source's zone exit,
///   an edit of a member record (`zone_changed`), the end of zone observation or an accepted restart wake
///   it, whichever comes first; later ones are inert. A sleep never ends the stream for the filter, so the
///   first fix after it gets the re-entry rim point with `breakBefore`.
/// - Commits run one after another in order and are never cancelled by `stop`. A commit that throws is
///   logged as `session` `commit_failed` and kept: the next commit sends it again first, in order. Every
///   commit is saved with the stay in `EngineStateStoring` before it is sent and removed once the sink has
///   stored it, so after a process exit the next launch replays what the store never confirmed, in order,
///   before anything new (#143). Every write first removes the fixes and the stay inside the latest zones, and
///   none happens until an unreadable stored state has been read; no fix or stay is saved without a current zone list.
///   A stay, `stop` and the end of the stream commit with `endOfStream`; a `stop` inside a zone does not.
///   Each commit's receipt reports the newest phone fix it inserted to `onRecorded`, marked current only
///   for the recording that made it.
/// - Zones not settled (DEC-062): on a fresh install `start` records nothing (it logs `session`
///   `held_for_zones` and begins no session) until the zone backup has restored the zones or the owner chose;
///   the shell calls `start` again then.
/// - Pause region (n20): a pause sets a leave region at the latest fix (`PauseRegionKeeper`); its exit
///   (`pauseRegionDidExit(at:)`) starts an idle engine or, while paused, reopens the stream.
@MainActor
public final class PhoneTrackingEngine {
    /// Receives the newest real phone fix each commit inserted, and whether the recording that made it is
    /// still the current one.
    public typealias Recorded = @MainActor (_ fix: Point, _ current: Bool) -> Void

    /// One update stream and the task consuming it.
    final class StreamRun {
        let number: Int
        let subscription: LocationSubscription
        let openedAt: Date
        var consumer: Task<Void, Never>?
        /// When the stream last delivered a usable fix; nil until its first.
        var lastUsableAt: Date?
        /// The unheard event that started this recording from idle (a fix or a visit, with its kind): its
        /// consumer handles it once, first, as it would any event of the stream.
        var recoveryEvent: LocationEvent?

        init(number: Int, subscription: LocationSubscription, openedAt: Date) {
            (self.number, self.subscription, self.openedAt) = (number, subscription, openedAt)
        }
    }

    /// A usable fix inside zones, waiting for the drain to finish.
    struct SleepCandidate {
        var circles: [ZoneCircle]
        var zones: [Zone]
        var fixTime: Date
    }

    /// What follows the drain of a sealed stream.
    struct Disposition {
        /// The cause of an explicit reopen, which takes precedence over a sleep candidate.
        var reopen: String?
        var candidate: SleepCandidate?
        /// A member record of the candidate changed during the drain: no sleep follows this drain, even if
        /// the record is restored or a newer inside fix makes another candidate.
        var invalidated = false
        /// The reopen is a watchdog probe's alone (`probing` is pending in this drain): its restore withdraws
        /// it, and otherwise the replacement may return to the candidate the drain ends with.
        var probe = false
        /// Every fix nobody heard that arrived during the drain and said nothing against the candidate it
        /// then had: each is re-checked against the candidate the drain actually ends with (N22 fix round 3).
        /// All are kept, so a newer imprecise fix never hides an older precise one (N22 fix round 4).
        var unheard: [LocationSample] = []

        /// A candidate this drain may still sleep on.
        var validCandidate: SleepCandidate? { invalidated ? nil : candidate }
    }

    /// A watchdog probe of a sleep, or of a drain towards one; its identity is its number. While its reopen
    /// is pending in the drain (`run` nil) its zones are the drain's candidate; afterwards the candidate the
    /// drain ended with, and the replacement stream that drain opened. A member edit ends it for good.
    struct WatchdogProbe {
        let number: Int
        var candidate: SleepCandidate?
        var run: StreamRun?
    }

    /// One zone sleep; its identity is the sleep token.
    final class Sleep {
        let number: Int
        let zones: [Zone]
        let circles: [ZoneCircle]
        let evidence: Date
        var wait: Task<Void, Never>?

        init(number: Int, zones: [Zone], circles: [ZoneCircle], evidence: Date) {
            self.number = number
            self.zones = zones
            self.circles = circles
            self.evidence = evidence
        }
    }

    enum Phase {
        case idle
        case streaming(StreamRun)
        case draining(StreamRun, Disposition)
        case sleeping(Sleep)
    }

    /// Acknowledgements for the ordering tests.
    enum Probe: Equatable {
        case opened(Int)
        case sealed(Int)
        case drained(Int)
        case snapshotApplied(generation: Int)
        case sleepRegistered(Int)
    }

    /// One `PointSink.commit` call.
    struct Commit {
        var points: [Point]
        var endOfStream: Bool
        var generation: Int
        /// The `PendingCommit` that keeps it across a process exit.
        var id: Int
    }

    let source: any LocationSampleSource
    let sink: any PointSink
    let zoneStore: any ZoneStoring
    let diagnostics: any DiagnosticsLog
    let state: any EngineStateStoring
    let bootTime: @Sendable () -> TimeInterval
    let now: @Sendable () -> Date
    let zonesSettled: @Sendable () -> Bool
    let backgroundRefresh: @MainActor () -> BackgroundRefresh?
    /// The setting as last logged, so a foreground logs only a change.
    var loggedRefresh: BackgroundRefresh?
    var pipeline: TrackingPipeline
    var sessions: (any LocationSessionHandle)?
    var pause: PauseRegionKeeper

    var phase: Phase = .idle {
        didSet { phaseChanged() }
    }
    /// The recording generation: changes on every start from idle and on `stop`.
    var generation = 0
    var streams = 0
    var sleeps = 0
    /// An explicit stop blocks automatic starts until a `.user` start or `restart(.tap)`.
    var stopBlocked = false
    /// The newest usable fix (or watchdog outside fix) this recording has seen. Sleep evidence only moves
    /// forward: a fix no newer than this neither makes nor clears a sleep candidate.
    var newestEvidence: Date?
    /// The current watchdog probe, until it ends.
    var probing: WatchdogProbe?
    var probes = 0

    /// The one zone observation, or the pause before the next (`openZoneObservation`), and its number.
    var zoneObserver: Task<Void, Never>?
    var zoneObservations = 0
    /// The current recording follows the zone observation: from its start until it or the observation ends.
    var recordingObservesZones = false
    /// The pause before an observation the store ended is opened again; tests shorten it.
    var zoneObservationPause: Duration = .seconds(5)
    /// The current recording's latest zone list; nil until its first snapshot, and after observation ended.
    var snapshot: [Zone]?
    var zones = ZoneSet(circles: [])
    var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
    var idleWaiters: [CheckedContinuation<Void, Never>] = []
    var settleWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    var settleWaiterCount = 0

    /// The tail of the ordered commit chain.
    var commits: Task<Void, Never>?
    /// Commits that threw, oldest first; the next commit sends them before its own.
    var unsent: [Commit] = []
    /// Every accepted commit the sink has not stored yet, as persisted; `unsent` starts from it on launch.
    var journal: [PendingCommit]
    var journalIDs: Int
    /// The last stream ended on its own: the next point sent starts a new segment (`ended()`).
    var breakOwed: Bool
    /// The previous process left commits in `journal`: the first start with settled zones replays them.
    var replayDue: Bool
    /// The stored boot time, written back with every save so a save never needs a read first.
    var storedBootTime: TimeInterval?
    /// The stored state has been read (or is known missing). Until then nothing is written (#143 review).
    var stateRecovered: Bool
    var stateUnreadableLogged = false
    var journalWriteFailing = false
    /// No event has gone through the pipeline yet, so a stay recovered late can still be adopted.
    var pipelineUntouched = true
    /// The latest zone list of the current observation, followed for the life of the engine (not only while
    /// recording): the journal and the stay are scrubbed against it before every write (#143 review). Nil until its
    /// first list and after it ended, which holds back writes of a stay or a fix (#190, #164).
    var journalZones: ZoneSet?
    /// Writes of the stay and journal still owed, and their retry (round 3).
    var journalWrites = JournalWrites()

    /// Points handed to the sink since this engine was made.
    public internal(set) var emittedCount = 0
    /// Receives each commit's inserted phone fix (the shell forwards it to the watchdog).
    public var onRecorded: Recorded?
    /// Receives each change of `activity` (the shell forwards it to the watchdog's silent-tracking alert).
    public var onActivity: (@MainActor (TrackingActivity) -> Void)?
    /// Told of every usable fix the stream receives, stored or not (for the silent-tracking alert).
    public var onUsableFix: (@MainActor () -> Void)?
    /// Told when a stream opens (true: a first start or a reopened stream) and when one ends on its own (false),
    /// which `onActivity` does not report. An explicit stop reaches `onActivity` instead.
    public var onRunChange: (@MainActor (_ running: Bool) -> Void)?
    var reportedActivity: TrackingActivity?
    var probe: ((Probe) -> Void)?

    public init(
        source: any LocationSampleSource, sink: any PointSink, zones: any ZoneStoring,
        diagnostics: any DiagnosticsLog, state: any EngineStateStoring,
        pauseRegion: (any PauseRegionMonitoring)? = nil,
        zonesSettled: @escaping @Sendable () -> Bool = { true },
        backgroundRefresh: @escaping @MainActor () -> BackgroundRefresh? = { BackgroundRefresh.current },
        bootTime: @escaping @Sendable () -> TimeInterval = { BootClock.currentBootTime() },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.source = source
        self.zonesSettled = zonesSettled
        self.backgroundRefresh = backgroundRefresh
        pause = PauseRegionKeeper(monitor: pauseRegion)
        self.sink = sink
        zoneStore = zones
        self.diagnostics = diagnostics
        self.state = state
        self.bootTime = bootTime
        self.now = now
        let stored: EngineSnapshot?
        do {
            stored = try state.load()
            stateRecovered = true
        } catch {
            stored = nil
            stateRecovered = false
        }
        pipeline = TrackingPipeline(stay: stored?.stay)
        storedBootTime = stored?.bootTime
        journal = stored?.pending ?? []
        breakOwed = stored?.breakOwed ?? false
        journalIDs = journal.map(\.id).max() ?? 0
        // The previous process's commits belong to no recording of this one (generation -1).
        unsent = journal.map { Commit(points: $0.points, endOfStream: $0.endOfStream, generation: -1, id: $0.id) }
        replayDue = !journal.isEmpty
        openZoneObservation()
    }

    /// False when idle: never started, stopped, or the stream ended on its own.
    public var isRunning: Bool {
        if case .idle = phase { return false }
        return true
    }

    /// True while location updates are stopped inside a zone.
    public var isZoneSleeping: Bool {
        if case .sleeping = phase { return true }
        return false
    }

    /// The open still period, if any.
    public var stay: Stay? { pipeline.stay }

    /// Logs `launch` with its reason and cause, then starts recording unless it already runs or the zones are
    /// not settled. A `.user` start lifts an explicit stop's block; any other start is refused while it holds.
    public func start(launch reason: LaunchReason) {
        let authorization = source.authorization()
        recordLaunch(reason, authorization: authorization)
        // Accepted points come before anything this launch records, and an explicit stop does not discard them.
        if zonesSettled() { replayJournal() }
        if reason == .user { stopBlocked = false }
        guard !stopBlocked else {
            diagnostics.record(TrackingPipeline.session("start_blocked", at: now()))
            return
        }
        guard case .idle = phase else { return }
        guard zonesSettled() else {
            diagnostics.record(TrackingPipeline.session("held_for_zones", at: now()))
            return
        }
        openRecording(launch: reason)
    }

    /// Restarts recording for the watchdog or a notification tap: from idle it starts, a streaming or
    /// draining engine reopens its stream after the drain, a sleeping one wakes. A start held for unsettled
    /// zones is `blocked`; the shell starts again once they settle. Logs `wake` with the cause and the outcome.
    @discardableResult
    public func restart(_ cause: EngineRestartCause) -> EngineRestartOutcome {
        if cause == .tap { stopBlocked = false }
        let outcome: EngineRestartOutcome
        if stopBlocked {
            outcome = .blocked
        } else {
            switch phase {
            case .idle:
                start(launch: cause == .tap ? .user : .location)
                // Zones that are not settled hold the start: no stream opened, so nothing may wait for its fix.
                outcome = isRunning ? .started : .blocked
            case .sleeping(let sleep):
                let woke = wake(sleep, trigger: cause == .tap ? .tap : .watchdog)
                if woke, cause == .watchdogProbe, case .streaming(let run) = phase {
                    probes += 1
                    probing = WatchdogProbe(
                        number: probes,
                        candidate: SleepCandidate(circles: sleep.circles, zones: sleep.zones, fixTime: sleep.evidence),
                        run: run)
                }
                outcome = woke ? .woke : .coalesced
            case .streaming, .draining:
                outcome = requestReopen(cause: cause.rawValue, probe: cause == .watchdogProbe) ? .reopening : .coalesced
            }
        }
        var line = TrackingPipeline.wake(cause == .tap ? .tap : .watchdog, at: now())
        line.fields["cause"] = .string(cause.rawValue)
        line.fields["action"] = .string("\(outcome)")
        diagnostics.record(line)
        return outcome
    }

    /// Stops recording: revokes the current stream or sleep, discards what is buffered, invalidates the
    /// sessions and releases the held point. Blocks automatic starts until a `.user` start.
    public func stop() {
        stopBlocked = true
        let old = phase
        guard !isIdle(old) else {
            // Not recording: only the sessions a stream that ended on its own left behind.
            sessions?.invalidate()
            sessions = nil
            noteActivity()
            return
        }
        // Inside a zone nothing is held, and ending the stream would reset the filter's inside state.
        if !Self.isInsideZone(old) { enqueueCommit([], endOfStream: true) }
        phase = .idle
        generation += 1
        probing = nil
        switch old {
        case .streaming(let run), .draining(let run, _):
            run.subscription.finishProducing()
            run.consumer?.cancel()
        case .sleeping(let sleep):
            sleep.wait?.cancel()
        case .idle:
            break
        }
        endObservation()
        sessions?.invalidate()
        sessions = nil
        var stopped = TrackingPipeline.session("stopped", at: now())
        stopped.fields["points"] = .int(emittedCount)
        diagnostics.record(stopped)
        resumeIdleWaiters()
    }

    /// Logs a `wake` the engine cannot see itself, such as the app coming to the foreground.
    public func recordWake(_ trigger: WakeTrigger) {
        diagnostics.record(TrackingPipeline.wake(trigger, at: now()))
        noteBackgroundRefresh()
    }

    /// Returns once the engine is idle (stopped or ended) and every commit has finished.
    public func finished() async {
        if !isIdle(phase) { await withCheckedContinuation { idleWaiters.append($0) } }
        while let tail = commits {
            await tail.value
            if commits == tail { break }
        }
    }
}
