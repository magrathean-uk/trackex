import Foundation
import TrackexHistory
import TrackexHubClient
import TrackexTracking
import TrackexWatchSync
import UserNotifications

/// The confirmed erase. Once the marker is durable, all erase steps are attempted.
@MainActor
struct ResetTrackex {
    enum Step: String, CaseIterable, Equatable {
        case saveRequest = "Save the reset request"
        case stopTracking = "Stop tracking"
        case cancelUploads = "Cancel uploads and background tasks"
        case cancelImports = "Cancel imports"
        case closeStore = "Close the history store"
        case eraseFiles = "Erase history, caches and logs"
        case clearSettings = "Erase settings"
        case clearPairing = "Remove hub pairing"
        case clearZones = "Remove the iCloud Keychain zone copy"
        case eraseWatch = "Erase the Apple Watch app"
        case finish = "Finish the reset"
    }

    /// A step that threw, with the error's domain and code (OSStatus for the Keychain) for the failure screen.
    struct Failure: Equatable {
        let step: Step
        let code: String
    }

    struct Result: Equatable {
        var failures: [Failure] = []
        var watch: WatchEraseDelivery.Outcome?
        var failed: [Step] { failures.map(\.step) }
    }

    let marker: ResetMarker
    let request: WatchErase
    var log = ResetLog(url: nil)
    let runStep: (Step) async throws -> WatchEraseDelivery.Outcome?

    func run() async -> Result {
        log.begin(request)
        do { try marker.save(request) } catch {
            let failure = Failure(step: .saveRequest, code: ResetLog.code(error))
            log.record(.saveRequest, "failed \(failure.code)")
            return Result(failures: [failure])
        }
        log.record(.saveRequest, "ok")
        var result = Result()
        for step in Step.allCases.dropFirst() {
            if step == .finish, !result.failures.isEmpty {
                log.record(step, "skipped")
                break
            }
            do {
                if let watch = try await runStep(step) { result.watch = watch }
                if step == .finish { try marker.remove() }
                log.record(step, result.watch.map { step == .eraseWatch ? "ok \($0)" : "ok" } ?? "ok")
            } catch {
                let failure = Failure(step: step, code: ResetLog.code(error))
                result.failures.append(failure)
                log.record(step, "failed \(failure.code)")
            }
        }
        return result
    }
}

/// A short plain-text record of the last reset: step names, outcomes and error codes, no personal data. It sits
/// next to the marker, outside the erased folders, so it survives the erase and a relaunch. A run that follows a
/// finished one starts a new log; a resumed or retried run appends, so the log keeps every attempt until a
/// reset finishes. The last finished run's log stays until the next reset for support.
final class ResetLog: @unchecked Sendable {
    static let live = ResetLog(url: AppServices.supportDirectory().deletingLastPathComponent()
        .appendingPathComponent("reset-log.txt"))
    static let finishedLine = "finish ok"

    let url: URL?
    private let lock = NSLock()

    init(url: URL?) { self.url = url }

    func begin(_ request: WatchErase) {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        lock.withLock {
            guard let url else { return }
            let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if previous.contains(Self.finishedLine) || previous.utf8.count > 32_768 { try? FileManager.default.removeItem(at: url) }
        }
        append("run \(Self.timestamp()) build \(build) request \(request.id.uuidString.prefix(8))")
    }

    func record(_ step: ResetTrackex.Step, _ outcome: String) {
        append("\(step) \(outcome)")
    }

    /// A step that finished but left something worth knowing, such as a Health call the system refused.
    func note(_ step: ResetTrackex.Step, _ text: String) {
        append("\(step) note \(text)")
    }

    var text: String {
        lock.withLock { url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "" }
    }

    private func append(_ line: String) {
        lock.withLock {
            guard let url else { return }
            let data = Data((line + "\n").utf8)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } else {
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try? AppServices.excludeFromBackup(url)
                }
            } catch {
                // The log is diagnostic only; the reset never depends on it.
            }
        }
    }

    private static func timestamp() -> String {
        Date().ISO8601Format()
    }

    /// Domain and code only, never a message or path: OSStatus for the Keychain, the underlying POSIX or
    /// Cocoa error where Foundation wraps one.
    nonisolated static func code(_ error: any Error) -> String {
        if case KeychainStoreError.status(let status) = error { return "OSStatus \(status)" }
        if let failure = error as? ResetFileFailure { return "\(code(failure.underlying)) at \(failure.place)" }
        let ns = error as NSError
        var text = "\(ns.domain) \(ns.code)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " (\(underlying.domain) \(underlying.code))"
        }
        return text
    }
}

/// A file the erase could not remove, named by its place in the sandbox (a fixed folder name, never a user path).
struct ResetFileFailure: Error {
    let place: String
    let underlying: any Error
}

/// Outside the data directories so a relaunch can finish a confirmed reset.
struct ResetMarker {
    static let live = Self(url: AppServices.supportDirectory().deletingLastPathComponent()
        .appendingPathComponent("reset-trackex.json"))
    let url: URL

    func pending() throws -> WatchErase? {
        let data: Data
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil }
        // An unreadable payload still marks a confirmed reset. Saving the replacement is the first step.
        return (try? JSONDecoder().decode(WatchErase.self, from: data)) ?? WatchErase()
    }

    func save(_ request: WatchErase) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? AppServices.excludeFromBackup(url)
    }

    func remove() throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

extension ResetTrackex {
    static func live(model: AppModel?, marker: ResetMarker, request: WatchErase, log: ResetLog = .live) -> Self {
        let services = model?.services
        var watch: WatchRuntime?
        let hub = services?.hub ?? HubClient()
        return Self(marker: marker, request: request, log: log) { step in
            switch step {
            case .stopTracking:
                if let detached = WatchFeature.detachForErase() { watch = detached }
                model?.stopTrackingForReset()
                PurgeOfferKeeper.replaceShared()
                if services == nil { CoreLocationWatchdogRegionMonitor().stop() }
            case .cancelUploads: await stopBackgroundWork(model: model, hub: hub)
            case .cancelImports:
                // Imports stop before this call can throw. Health refuses to disable background delivery for an
                // app it never authorised (HKError 5) or while it is locked; that is a registration, not data,
                // and the erase must not stop on it.
                do { try await ImportRuntime.stop() } catch { log.note(step, "Health background delivery \(ResetLog.code(error))") }
            case .closeStore:
                ZoneRestore.stop()
                await watch?.run.value
                await services?.engine.finished()
                services?.log.stopWriting()
                try services?.store.close()
            case .clearPairing: try await hub.erasePairing()
            case .eraseWatch:
                let link = watch?.link ?? WatchConnectivityLink(watchLogDirectory: AppServices.watchLogDirectory())
                link.retire()
                return try await link.eraseWatch(request)
            default: try await eraseLocalData(step, log: log)
            }
            return nil
        }
    }

    private static func stopBackgroundWork(model: AppModel?, hub: HubClient) async {
        await hub.stopRequests()
        await TrackexTelemetry.stopSending()
        if let services = model?.services {
            await services.outbox.stop()
            await model?.rotation?.value
            await services.history.stop()
            services.routeTiles.stop()
            await services.location.stop()
            await services.watchdog.stopForReset()
        } else {
            let uploader = BackgroundBatchUploader(directory: AppServices.supportDirectory().appendingPathComponent("uploads"))
            await uploader.stop()
            await CoreLocationSampleSource().stop()
        }
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    private static func eraseLocalData(_ step: Step, log: ResetLog) async throws {
        switch step {
        case .eraseFiles:
            let kept = try await Task.detached(priority: .userInitiated) { try eraseFiles() }.value
            for note in kept { log.note(step, note) }
        case .clearSettings:
            guard let domain = Bundle.main.bundleIdentifier else { throw CocoaError(.fileWriteUnknown) }
            UserDefaults.standard.removePersistentDomain(forName: domain)
        case .clearZones: try KeychainZoneVault().delete()
        case .finish:
            UserDefaults.standard.set(OnboardingPageID.welcome.rawValue, forKey: ShellRouter.onboardingPageKey)
            UserDefaults.standard.set(true, forKey: ShellRouter.resetRecordingHoldKey)
        default: break
        }
    }

    /// Removes the app's own data. The sandbox roots (Caches, Documents, tmp) belong to the system and are
    /// emptied, not removed; the Trackex folders under Application Support are removed whole. Returns notes for
    /// system folders the sandbox kept.
    @discardableResult
    nonisolated static func eraseFiles(manager: FileManager = .default,
                                       support: URL = AppServices.supportDirectory()) throws -> [String] {
        let roots = manager.urls(for: .cachesDirectory, in: .userDomainMask)
            + manager.urls(for: .documentDirectory, in: .userDomainMask)
            + [manager.temporaryDirectory]
        return try eraseFiles(owned: ownedFolders(support: support), emptied: roots, manager: manager)
    }

    /// The folders in Application Support that hold data of this phone. The usage counts not yet sent are among them:
    /// they say roughly how many days of history there were and whether a hub was paired.
    nonisolated static func ownedFolders(support: URL) -> [URL] {
        let base = support.deletingLastPathComponent()
        return [support, base.appendingPathComponent("Pilot"), base.appendingPathComponent(TrackexTelemetry.usageFolder)]
    }

    /// A folder a system service keeps in the app's sandbox roots (`com.apple.nsurlsessiond`, Metal shader
    /// caches). It holds no Trackex data, and the sandbox may refuse to remove it on a phone.
    nonisolated static func isSystemManaged(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix("com.apple.")
    }

    @discardableResult
    nonisolated static func eraseFiles(owned: [URL], emptied: [URL], manager: FileManager) throws -> [String] {
        var failure: (any Error)?
        var kept: [String] = []
        func remove(_ url: URL, place: String) {
            // A second pass covers a file a stopping writer created while the folder was being removed.
            for attempt in 0..<2 {
                do {
                    try removeFile(url, manager: manager)
                    if !manager.fileExists(atPath: url.path) { return }
                    if attempt == 1 { failure = ResetFileFailure(place: place, underlying: CocoaError(.fileWriteUnknown)) }
                } catch {
                    if attempt == 1 { failure = ResetFileFailure(place: place, underlying: error) }
                }
            }
        }
        for folder in owned { remove(folder, place: folder.lastPathComponent) }
        for root in emptied {
            let items: [URL]
            do {
                items = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            } catch CocoaError.fileReadNoSuchFile {
                continue
            } catch {
                failure = ResetFileFailure(place: root.lastPathComponent, underlying: error)
                continue
            }
            for item in items {
                if isSystemManaged(item) {
                    do { try removeFile(item, manager: manager) } catch {
                        kept.append("kept \(root.lastPathComponent)/\(item.lastPathComponent) \(ResetLog.code(error))")
                    }
                } else {
                    remove(item, place: root.lastPathComponent)
                }
            }
        }
        if let failure { throw failure }
        return kept
    }

    private nonisolated static func removeFile(_ url: URL, manager: FileManager) throws {
        do { try manager.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}
