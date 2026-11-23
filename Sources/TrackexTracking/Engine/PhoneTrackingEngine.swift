import Foundation
import TrackexCore

/// The phone tracking engine v2 (M03-T04): runs a `LocationSampleSource` through `TrackingPipeline`
/// and commits everything it keeps, markers included, through `PointSink` as the `.phone` stream.
///
/// - Launch: the shell calls `start(launch:)` from `didFinishLaunching` on every launch, background
///   relaunches (significant change, visit, zone exit) included. `start` logs `launch` with the
///   `reason` and the `cause` (`LaunchCause`: user, reboot or OS termination) and creates the source's
///   sessions and its update stream synchronously, so on iOS the service session and
///   liveUpdates restart inside `didFinishLaunching`, as Apple requires for a relaunch.
/// - Outage: a stream that ends on its own (the live stream gave up after its bounded restarts) makes
///   the engine report not running, so the shell's foreground check and the watchdog's region-exit
///   restart call `start` again. The sessions, and so the significant-change and visit monitors, stay
///   registered meanwhile; `start` reuses them and only `stop` invalidates them.
/// - Markers: a still period gives one `arrived` and one `left` marker and no points (see
///   `TrackingPipeline`); the open stay is persisted through `EngineStateStoring`.
/// - Zone sleep: a usable fix inside an excluded zone is committed without `endOfStream` (the sink drops
///   it, releases the held point and places the rim point), then the engine stops location updates (it
///   cancels the task that consumes the stream), logs `zone` `enter` and waits in `waitUntilOutside`
///   for the zone exit event. On the exit it logs `zone` `exit` and `wake` `zone_exit` and opens a new
///   update stream. The sleep never ends the stream, so `ZoneFiltering` keeps its inside state and the
///   first fix after the exit gets the re-entry rim point with `breakBefore`. The sessions stay up
///   during the sleep, so significant-change monitoring still relaunches the app.
/// - Commits run one after another in order and are never cancelled by `stop`. A commit that throws is
///   logged as `session` `commit_failed` and kept: the next commit sends it again first, in order. A
///   stay, `stop` and the end of the stream commit with `endOfStream`, so the point `ZoneFiltering`
///   holds back is released; a `stop` during a zone sleep does not (nothing is held then).
/// - Zones not settled (DEC-062): on a fresh install `start` records nothing (it logs `session`
///   `held_for_zones` and begins no session) until the zone backup has restored the zones or the owner chose
///   to start without them; the shell calls `start` again then.
/// - Pause region (n20): a pause sets a leave region at the latest fix (`PauseRegionKeeper`); its exit
///   (`pauseRegionDidExit(at:)`) starts a stopped engine or, while paused, opens a new update stream.
@MainActor
public final class PhoneTrackingEngine {
    public typealias Output = @Sendable ([Point]) async -> Void

    private enum StreamOutcome { case ended, cancelled, sleep([ZoneCircle]) }

    /// One `PointSink.commit` call.
    private struct Commit {
        var points: [Point]
        var endOfStream: Bool
    }

    private let source: any LocationSampleSource
    private let sink: any PointSink
    private let zoneStore: any ZoneStoring
    private let diagnostics: any DiagnosticsLog
    private let state: any EngineStateStoring
    private let bootTime: @Sendable () -> TimeInterval
    private let now: @Sendable () -> Date
    private let zonesSettled: @Sendable () -> Bool
    private var pipeline: TrackingPipeline
    private var zones = ZoneSet(circles: [])
    private var zonesLoaded = false
    private var sessions: (any LocationSessionHandle)?
    /// Runs one recording: the stream pumps and the zone sleeps between them.
    private var runner: Task<Void, Never>?
    /// The last recording's runner, kept after `stop` for `finished()`.
    private var lastRunner: Task<Void, Never>?
    /// Consumes the current update stream; cancelling it stops the stream.
    private var pump: Task<StreamOutcome, Never>?
    private var zoneWatcher: Task<Void, Never>?
    /// The tail of the ordered commit chain.
    private var commits: Task<Void, Never>?
    /// Commits that threw, oldest first; the next commit sends them before its own.
    private var unsent: [Commit] = []
    /// Identifies the current recording, so a stream that ends after a restart is not mistaken for it.
    private var generation = 0
    private var pause: PauseRegionKeeper
    /// The pump was cancelled to open a new update stream, not to end the recording.
    private var reopenPending = false

    /// Points handed to the sink since this engine was made.
    public private(set) var emittedCount = 0
    /// True while location updates are stopped inside a zone.
    public private(set) var isZoneSleeping = false

    public init(
        source: any LocationSampleSource, sink: any PointSink, zones: any ZoneStoring,
        diagnostics: any DiagnosticsLog, state: any EngineStateStoring,
        pauseRegion: (any PauseRegionMonitoring)? = nil,
        zonesSettled: @escaping @Sendable () -> Bool = { true },
        bootTime: @escaping @Sendable () -> TimeInterval = { BootClock.currentBootTime() },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.source = source
        self.zonesSettled = zonesSettled
        pause = PauseRegionKeeper(monitor: pauseRegion)
        self.sink = sink
        zoneStore = zones
        self.diagnostics = diagnostics
        self.state = state
        self.bootTime = bootTime
        self.now = now
        pipeline = TrackingPipeline(stay: state.load()?.stay)
    }

    /// The pilot shell's initialiser until M03-T09 passes the store: `output` stands in for the
    /// `PointSink` (it receives every non-empty commit), there are no zones, and the launch state lives
    /// in `UserDefaults.standard`.
    public convenience init(
        source: any LocationSampleSource, diagnostics: any DiagnosticsLog,
        now: @escaping @Sendable () -> Date = { Date() }, output: @escaping Output
    ) {
        self.init(
            source: source, sink: OutputPointSink(output: output), zones: NoZones(), diagnostics: diagnostics,
            state: UserDefaultsEngineStateStore(), now: now)
    }

    /// False once the stream ended on its own, even though the monitors stay registered.
    public var isRunning: Bool { runner != nil }

    /// The open still period, if any.
    public var stay: Stay? { pipeline.stay }

    /// Logs `launch` with its reason and cause, then starts recording unless it already runs or the zones are not settled.
    public func start(launch reason: LaunchReason) {
        let authorization = source.authorization()
        recordLaunch(reason, authorization: authorization)
        guard runner == nil else { return }
        guard zonesSettled() else {
            diagnostics.record(TrackingPipeline.session("held_for_zones", at: now()))
            return
        }
        reopenPending = false
        // After a stream that ended on its own the sessions are still held, with their monitors
        // registered: a restart reuses them instead of registering the monitors a second time.
        if sessions == nil { sessions = source.beginSessions() }
        let stream = source.updates()
        var started = TrackingPipeline.session("started", at: now())
        started.fields["launch"] = .string(reason.rawValue)
        diagnostics.record(started)
        generation += 1
        let current = generation
        let zoneStore = zoneStore
        zoneWatcher = Task { [weak self] in
            for await list in zoneStore.updates() {
                guard let self, !Task.isCancelled else { return }
                self.zones = ZoneSet(circles: list.map(\.circle))
                self.zonesLoaded = true
            }
        }
        let first = Task { await self.drain(stream) }
        pump = first
        let task = Task { await self.run(first: first, generation: current) }
        runner = task
        lastRunner = task
    }

    /// Stops recording: ends the update stream or the zone sleep, invalidates the sessions and
    /// releases the held point.
    public func stop() {
        guard let task = runner else {
            // Not recording: only the sessions a stream that ended on its own left behind.
            sessions?.invalidate()
            sessions = nil
            return
        }
        runner = nil
        reopenPending = false
        task.cancel()
        pump?.cancel()
        pump = nil
        zoneWatcher?.cancel()
        zoneWatcher = nil
        sessions?.invalidate()
        sessions = nil
        // Inside a zone nothing is held, and ending the stream would reset the filter's inside state.
        if !isZoneSleeping { enqueueCommit([], endOfStream: true) }
        isZoneSleeping = false
        var stopped = TrackingPipeline.session("stopped", at: now())
        stopped.fields["points"] = .int(emittedCount)
        diagnostics.record(stopped)
    }

    /// Logs a `wake` the engine cannot see itself, such as the app coming to the foreground.
    public func recordWake(_ trigger: WakeTrigger) {
        diagnostics.record(TrackingPipeline.wake(trigger, at: now()))
    }

    /// Returns once the recording has ended or was stopped and every commit has finished.
    public func finished() async {
        await lastRunner?.value
        await commits?.value
    }

    // MARK: Launch

    private func recordLaunch(_ reason: LaunchReason, authorization: LocationAuthorization) {
        let boot = bootTime()
        var snapshot = state.load() ?? EngineSnapshot()
        let launch = LaunchCause.classify(reason: reason, storedBootTime: snapshot.bootTime, bootTime: boot)
        snapshot.bootTime = boot
        snapshot.stay = pipeline.stay
        state.save(snapshot)
        var fields: [String: DiagnosticsValue] = [
            "reason": .string(reason.rawValue),
            "cause": .string(launch.cause.rawValue),
            "after_reboot": .bool(launch.afterReboot),
            "authorization": .string(TrackingPipeline.name(of: authorization)),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier))
        ]
        fields.merge(pause.regionFields()) { $1 }
        pause.noteLaunch(reason)
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .launch, fields: fields))
    }

    // MARK: Recording

    private func run(first: Task<StreamOutcome, Never>, generation current: Int) async {
        var pumpTask = first
        while true {
            let outcome = await pumpTask.value
            guard !Task.isCancelled, current == generation else { return }
            if case .sleep(let circles) = outcome {
                guard await sleep(until: circles), !Task.isCancelled, current == generation else { return }
            } else if case .cancelled = outcome, reopenPending {
                reopenPending = false
            } else {
                break
            }
            let stream = source.updates()
            pumpTask = Task { await self.drain(stream) }
            pump = pumpTask
        }
        await streamEnded(generation: current)
    }

    /// Consumes one update stream until it ends, the engine stops, or a fix lies inside a zone. In the
    /// last case it cancels itself, which stops the stream, and drops the events still buffered.
    private func drain(_ stream: AsyncStream<LocationEvent>) async -> StreamOutcome {
        if !zonesLoaded, let list = try? await zoneStore.zones() {
            zones = ZoneSet(circles: list.map(\.circle))
            zonesLoaded = true
        }
        var sleepZones: [ZoneCircle]?
        for await event in stream {
            guard sleepZones == nil, !Task.isCancelled else { continue }
            pause.note(event)
            let stayBefore = pipeline.stay
            let wasStationary = pipeline.isStationary
            let step = pipeline.handle(event, now: now(), zones: zones)
            for line in step.diagnostics { diagnostics.record(line) }
            if let line = pause.update(event, stationary: pipeline.isStationary, paused: !wasStationary, at: now()) {
                diagnostics.record(line)
            }
            if pipeline.stay != stayBefore { saveStay() }
            if !step.points.isEmpty || step.endsStream {
                await enqueueCommit(step.points, endOfStream: step.endsStream).value
            }
            if !step.sleepZones.isEmpty {
                sleepZones = step.sleepZones
                isZoneSleeping = true
                pump?.cancel()
            }
        }
        if let sleepZones { return .sleep(sleepZones) }
        return Task.isCancelled ? .cancelled : .ended
    }

    /// Waits in the zones until the source reports the exit. False when the engine stopped meanwhile.
    private func sleep(until circles: [ZoneCircle]) async -> Bool {
        isZoneSleeping = true
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: [
            "transition": .string("enter"), "zones": .int(circles.count)
        ]))
        do {
            try await source.waitUntilOutside(circles)
        } catch {
            guard !Task.isCancelled else { return false }
            // Any other failure resumes tracking: recording too much beats sleeping for ever.
            diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: [
                "transition": .string("wait_failed"), "error": .string("\(error)")
            ]))
        }
        guard !Task.isCancelled else { return false }
        isZoneSleeping = false
        pipeline.resume()
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: ["transition": .string("exit")]))
        diagnostics.record(TrackingPipeline.wake(.zoneExit, at: now()))
        return true
    }

    /// The source finished its stream on its own (the live stream gave up after its bounded restarts):
    /// release the held point and report not running, so a foreground activation or the watchdog's
    /// region-exit restart starts it again. The sessions stay, and with them the significant-change and
    /// visit monitors, which relaunch the app; `start` reuses them and `stop` ends them.
    private func streamEnded(generation ended: Int) async {
        guard runner != nil, generation == ended else { return }
        runner = nil
        pump = nil
        zoneWatcher?.cancel()
        zoneWatcher = nil
        let finish = enqueueCommit([], endOfStream: true)
        var line = TrackingPipeline.session("ended", at: now())
        line.fields["points"] = .int(emittedCount)
        diagnostics.record(line)
        await finish.value
    }

    // MARK: Output

    /// Appends one commit to the ordered chain. The chain's tasks are unstructured, so cancelling the
    /// pump or the runner never interrupts a commit.
    @discardableResult
    private func enqueueCommit(_ points: [Point], endOfStream: Bool) -> Task<Void, Never> {
        emittedCount += points.count
        let previous = commits
        let task = Task {
            await previous?.value
            await self.deliver(Commit(points: points, endOfStream: endOfStream))
        }
        commits = task
        return task
    }

    /// Sends the commits that threw earlier, then `commit`, in order. A commit that throws is logged and
    /// kept with the ones after it, so a store that is briefly unavailable (for example before first
    /// unlock) loses nothing and the filter still sees the stream in order.
    private func deliver(_ commit: Commit) async {
        var queue = unsent + [commit]
        unsent = []
        while let next = queue.first {
            do {
                _ = try await sink.commit(next.points, origin: .phone, endOfStream: next.endOfStream)
                queue.removeFirst()
            } catch {
                unsent = queue
                diagnostics.record(DiagnosticsEvent(kind: .session, fields: [
                    "state": .string("commit_failed"), "points": .int(queue.reduce(0) { $0 + $1.points.count }),
                    "error": .string("\(error)")
                ]))
                return
            }
        }
    }

    private func saveStay() {
        var snapshot = state.load() ?? EngineSnapshot()
        snapshot.stay = pipeline.stay
        state.save(snapshot)
    }
}

extension PhoneTrackingEngine {
    /// The pause region reported an exit (`coordinate`: Core Location's recent fix, if any). Not running
    /// (an iOS relaunch, or a stream that ended): starts recording. Paused: ends the pause and opens a new
    /// update stream, so live updates resume. Logs `wake` `pause_exit` with the `action` taken.
    public func pauseRegionDidExit(at coordinate: Coordinate? = nil) {
        pause.noteExit(at: coordinate)
        let action: PauseExitAction = runner == nil ? .started
            : isZoneSleeping ? .zoneSleep : pipeline.isStationary ? .resumed : .running
        diagnostics.record(pause.exitLine(action, at: now()))
        switch action {
        case .started:
            start(launch: .location)
        case .resumed:
            pipeline.resume(at: now())
            pause.reset()
            diagnostics.record(TrackingPipeline.session("resumed", at: now()))
            reopenPending = true
            pump?.cancel()
        case .zoneSleep, .running:
            break
        }
    }

    /// Stops monitoring the pause region, so it no longer relaunches the app (the Diagnostics screen's
    /// "Stop relaunch services and exit").
    public func stopPauseRegion() {
        pause.monitor?.stopPause()
    }
}

/// Adapts the pilot shell's output closure to `PointSink`.
private struct OutputPointSink: PointSink {
    let output: PhoneTrackingEngine.Output

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        if !points.isEmpty { await output(points) }
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}

/// No zones, for the pilot shell.
private struct NoZones: ZoneStoring {
    func zones() async throws -> [Zone] { [] }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        AsyncStream { continuation in
            continuation.yield([])
            continuation.finish()
        }
    }
}
