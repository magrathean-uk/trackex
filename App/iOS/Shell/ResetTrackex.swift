import Foundation
import TrackexHistory
import TrackexHubClient
import TrackexTracking
import TrackexWatchSync
import UserNotifications

/// The confirmed erase. The steps run in order and each failure is reported after the remaining work.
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

    let runStep: (Step) async throws -> WatchEraseDelivery.Outcome?

    func run() async -> Result {
        var result = Result()
        for step in Step.allCases {
            if step == .finish, !result.failed.isEmpty { break }
            do {
                if let watch = try await runStep(step) { result.watch = watch }
            } catch {
                result.failed.append(step)
            }
        }
        return result
    }
}

extension ResetTrackex {
    private static var requestFile: URL {
        AppServices.supportDirectory().deletingLastPathComponent().appendingPathComponent("reset-trackex.json")
    }

    static func pendingRequest() throws -> WatchErase? {
        do { return try JSONDecoder().decode(WatchErase.self, from: Data(contentsOf: requestFile)) } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    static func live(model: AppModel?, request pending: WatchErase? = nil) -> Self {
        let services = model?.services
        let watch = WatchFeature.detachForErase()
        let link = watch?.link ?? WatchConnectivityLink(watchLogDirectory: AppServices.watchLogDirectory())
        link.retire()
        let request = pending ?? WatchErase()
        let hub = services?.hub ?? HubClient()
        return Self { step in
            switch step {
            case .stopTracking:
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
            case .eraseWatch: return try await link.eraseWatch(request)
            default: try await eraseLocalData(step, request: request)
            }
            return nil
        }
    }

    private static func eraseLocalData(_ step: Step, request: WatchErase) async throws {
        switch step {
        case .saveRequest: try saveRequest(request)
        case .eraseFiles: try await Task.detached(priority: .userInitiated) { try eraseFiles() }.value
        case .clearSettings:
            guard let domain = Bundle.main.bundleIdentifier else { throw CocoaError(.fileWriteUnknown) }
            UserDefaults.standard.removePersistentDomain(forName: domain)
        case .clearZones: try KeychainZoneVault().delete()
        case .finish:
            UserDefaults.standard.set(OnboardingPageID.welcome.rawValue, forKey: ShellRouter.onboardingPageKey)
            try removeFile(requestFile)
        default: break
        }
    }

    private static func saveRequest(_ request: WatchErase) throws {
        let file = requestFile
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? AppServices.excludeFromBackup(file)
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
