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

    struct Result: Equatable {
        var failed: [Step] = []
        var watch: WatchEraseDelivery.Outcome?
    }

    let marker: ResetMarker
    let request: WatchErase
    let runStep: (Step) async throws -> WatchEraseDelivery.Outcome?

    func run() async -> Result {
        do { try marker.save(request) } catch { return Result(failed: [.saveRequest]) }
        var result = Result()
        for step in Step.allCases.dropFirst() {
            if step == .finish, !result.failed.isEmpty { break }
            do {
                if let watch = try await runStep(step) { result.watch = watch }
                if step == .finish { try marker.remove() }
            } catch {
                result.failed.append(step)
            }
        }
        return result
    }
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
    static func live(model: AppModel?, marker: ResetMarker, request: WatchErase) -> Self {
        let services = model?.services
        var watch: WatchRuntime?
        let hub = services?.hub ?? HubClient()
        return Self(marker: marker, request: request) { step in
            switch step {
            case .stopTracking:
                if let detached = WatchFeature.detachForErase() { watch = detached }
                model?.stopTrackingForReset()
                if services == nil { CoreLocationWatchdogRegionMonitor().stop() }
            case .cancelUploads:
                await hub.stopRequests()
                if let services {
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
            case .cancelImports: try await ImportRuntime.stop()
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
            default: try await eraseLocalData(step)
            }
            return nil
        }
    }

    private static func eraseLocalData(_ step: Step) async throws {
        switch step {
        case .eraseFiles: try await Task.detached(priority: .userInitiated) { try eraseFiles() }.value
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

    private nonisolated static func eraseFiles() throws {
        let manager = FileManager.default
        let support = AppServices.supportDirectory()
        // These are the app's sandbox directories. User-selected files live outside them.
        let folders = [support, support.deletingLastPathComponent().appendingPathComponent("Pilot")]
            + manager.urls(for: .cachesDirectory, in: .userDomainMask)
            + manager.urls(for: .documentDirectory, in: .userDomainMask)
        var failure: (any Error)?
        for folder in folders {
            do { try removeFile(folder) } catch { failure = error }
        }
        do {
            let temporaryFiles = try manager.contentsOfDirectory(at: manager.temporaryDirectory, includingPropertiesForKeys: nil)
            for item in temporaryFiles {
                do { try removeFile(item) } catch { failure = error }
            }
        } catch CocoaError.fileReadNoSuchFile {
            // No exports or other temporary files.
        } catch { failure = error }
        if let failure { throw failure }
    }

    private nonisolated static func removeFile(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}
