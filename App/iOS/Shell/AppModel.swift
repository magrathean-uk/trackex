import Foundation
import Observation
import Synchronization
import TrackexCore
import TrackexDiagnostics
import TrackexTracking
import TrackexWatchSync
import UIKit

/// The launch facts the arrival classifier reads from any thread.
private final class ProcessState: Sendable {
    private let state: Mutex<(reason: LaunchReason, hasBeenActive: Bool)> = Mutex((.user, false))
    let start = Date()

    func setReason(_ reason: LaunchReason) { state.withLock { $0.reason = reason } }
    func markActive() { state.withLock { $0.hasBeenActive = true } }
    var classifier: ArrivalClassifier {
        state.withLock { ArrivalClassifier(launchReason: $0.reason, processStart: start, hasBeenActive: $0.hasBeenActive) }
    }
}

/// Everything the pilot shell builds once per process: the log, the file queue, the tracking engine, the
/// watch receiver and the heartbeat. Views read it; `AppDelegate` starts it from `didFinishLaunching`.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    let identity = BuildInfo.identity()
    @ObservationIgnored let log: JSONLinesDiagnosticsLog
    @ObservationIgnored let settingsStore: PilotSettingsStore
    @ObservationIgnored private let engine: PhoneTrackingEngine
    @ObservationIgnored private let link: WatchConnectivityLink
    @ObservationIgnored private let receiver: PilotWatchReceiver
    @ObservationIgnored private let process = ProcessState()
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private(set) var exitInBackground: ExitInBackground!

    private(set) var settings: PilotSettings
    private(set) var linkStatus = WatchLinkStatus()
    private(set) var lastFix: Coordinate?
    private(set) var exitArmed = false

    private init() {
        let root = Self.supportDirectory()
        let identity = BuildInfo.identity()
        let log = JSONLinesDiagnosticsLog(directory: root.appendingPathComponent("diagnostics"), identity: identity)
        let store = PilotSettingsStore(defaults: .standard)
        // The pilot cannot run without its queue directory; failing here is the loud outcome.
        // swiftlint:disable:next force_try
        let sink = try! FileQueuePointSink(directory: root.appendingPathComponent("queue"))
        let link = WatchConnectivityLink(watchLogDirectory: root.appendingPathComponent("watch-logs"))
        let process = process
        self.log = log
        settingsStore = store
        settings = store.current
        self.link = link
        receiver = PilotWatchReceiver(
            sink: sink, settings: { store.current.contextSettings },
            installIDs: UserDefaultsInstallIDStore(defaults: .standard), diagnostics: log,
            classifier: {
                let isActive = await MainActor.run { UIApplication.shared.applicationState == .active }
                return process.classifier.classify(now: Date(), isActive: isActive)
            },
            send: { context in try link.send(context) })
        engine = PhoneTrackingEngine(source: CoreLocationSampleSource(), diagnostics: log) { [log] points in
            do {
                _ = try await sink.commit(points, origin: .phone, endOfStream: false)
            } catch {
                log.record(DiagnosticsEvent(kind: .session, fields: ["event": .string("commit_failed"), "error": .string("\(error)")]))
            }
            if let last = points.last {
                let fix = Coordinate(latitude: last.latitude, longitude: last.longitude)
                await MainActor.run { AppModel.shared.lastFix = fix }
            }
        }
        exitInBackground = ExitInBackground(
            record: { [unowned self] in recordExitInBackground() },
            terminate: { [log] in
                log.flush()
                kill(getpid(), SIGKILL)
            })
    }

    private static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Pilot", isDirectory: true)
    }

    /// `didFinishLaunching`, background relaunches included: the engine logs `launch` with `reason` and
    /// starts recording, the watch session activates and the stored acknowledgement is republished.
    func launch(reason: LaunchReason) {
        process.setReason(reason)
        engine.start(launch: reason)
        link.attach(receiver)
        // The launch republish waits for the session to activate: updateApplicationContext throws before.
        link.setOnActivated { [weak self] in
            guard let self else { return }
            Task {
                await self.receiver.launch()
                await self.refreshStatus()
            }
        }
        link.activate()
        Task {
            await refreshStatus()
            restartHeartbeat()
        }
    }

    func sceneBecameActive() {
        process.markActive()
        exitInBackground.appDidBecomeActive()
        engine.recordWake(.foreground)
    }

    func sceneEnteredBackground() { exitInBackground.appDidEnterBackground() }

    // MARK: Diagnostics screen actions

    func update(_ change: (inout PilotSettings) -> Void) {
        settings = settingsStore.update(change)
        restartHeartbeat()
    }

    func announcePhase(_ phase: Int) {
        update { $0.phase = phase }
        log.record(DiagnosticsEvent(kind: .session, fields: [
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

    /// The phone's log, then every log file received from the watch, for the share sheet.
    func exportItems() throws -> [URL] {
        [try log.exportFile()] + link.watchLogFiles()
    }

    func refreshStatus() async { linkStatus = await receiver.currentStatus() }

    private func recordExitInBackground() {
        var fields: [String: DiagnosticsValue] = ["event": .string("exit_in_background")]
        if let fix = lastFix {
            fields["lat"] = .double(fix.latitude)
            fields["lon"] = .double(fix.longitude)
        }
        log.record(DiagnosticsEvent(kind: .session, fields: fields))
    }

    /// While the engine records, publishes the whole context now and then every `heartbeatSeconds`.
    private func restartHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if engine.isRunning { await receiver.publish() }
                await refreshStatus()
                let seconds = settings.heartbeatSeconds
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            }
        }
    }
}
