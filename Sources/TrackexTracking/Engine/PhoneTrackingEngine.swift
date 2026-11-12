import Foundation
import TrackexCore

/// The phone tracking engine v1: runs a `LocationSampleSource`, keeps the fixes that pass
/// `TrackingPipeline` and hands them, in order, to `output`.
///
/// The shell calls `start(launch:)` from `didFinishLaunching` on every launch, background
/// relaunches included. `start` creates the source's sessions and its update stream synchronously,
/// so on iOS the background activity session, liveUpdates and the significant-change and visit
/// monitoring are recreated inside `didFinishLaunching`, as Apple requires for a relaunch.
@MainActor
public final class PhoneTrackingEngine {
    public typealias Output = @Sendable ([Point]) async -> Void

    /// The accuracy tier the iOS source asks for while moving (Q6: Apple's 10 m tier).
    public static let accuracyTierMetres = 10

    private let source: any LocationSampleSource
    private let diagnostics: any DiagnosticsLog
    private let now: @Sendable () -> Date
    private let output: Output
    private var pipeline = TrackingPipeline()
    private var sessions: (any LocationSessionHandle)?
    private var consumer: Task<Void, Never>?
    /// Identifies the current recording, so a stream that ends after a restart is not mistaken for it.
    private var generation = 0
    /// Points handed to `output` since this engine was made.
    public private(set) var emittedCount = 0

    public init(
        source: any LocationSampleSource, diagnostics: any DiagnosticsLog,
        now: @escaping @Sendable () -> Date = { Date() }, output: @escaping Output
    ) {
        self.source = source
        self.diagnostics = diagnostics
        self.now = now
        self.output = output
    }

    public var isRunning: Bool { consumer != nil }

    /// Logs `launch` with its reason, then starts recording unless it already runs.
    public func start(launch reason: LaunchReason) {
        let authorization = source.authorization()
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .launch, fields: [
            "reason": .string(reason.rawValue),
            "authorization": .string(TrackingPipeline.name(of: authorization))
        ]))
        guard consumer == nil else { return }
        sessions = source.beginSessions()
        let stream = source.updates()
        var started = TrackingPipeline.session("started", at: now())
        started.fields["launch"] = .string(reason.rawValue)
        started.fields["tier_m"] = .int(Self.accuracyTierMetres)
        diagnostics.record(started)
        generation += 1
        let current = generation
        consumer = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                await self.consume(event)
            }
            self?.streamEnded(generation: current)
        }
    }

    /// Stops recording: ends the update stream and invalidates the sessions.
    public func stop() {
        guard let task = consumer else { return }
        consumer = nil
        task.cancel()
        sessions?.invalidate()
        sessions = nil
        var stopped = TrackingPipeline.session("stopped", at: now())
        stopped.fields["points"] = .int(emittedCount)
        diagnostics.record(stopped)
    }

    /// Logs a `wake` the engine cannot see itself, such as the app coming to the foreground.
    public func recordWake(_ trigger: WakeTrigger) {
        diagnostics.record(TrackingPipeline.wake(trigger, at: now()))
    }

    /// Returns once the update stream has ended or the engine was stopped.
    public func finished() async {
        await consumer?.value
    }

    private func consume(_ event: LocationEvent) async {
        let step = pipeline.handle(event, now: now())
        for line in step.diagnostics { diagnostics.record(line) }
        guard !step.points.isEmpty else { return }
        emittedCount += step.points.count
        await output(step.points)
    }

    /// The source finished its stream on its own: record it and release the sessions.
    private func streamEnded(generation ended: Int) {
        guard consumer != nil, generation == ended else { return }
        consumer = nil
        sessions?.invalidate()
        sessions = nil
        var ended = TrackingPipeline.session("ended", at: now())
        ended.fields["points"] = .int(emittedCount)
        diagnostics.record(ended)
    }
}
