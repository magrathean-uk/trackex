import Foundation
import TrackexDiagnostics
import TrackexWatchSync
import UserNotifications
import WidgetKit

extension WatchEraseCheckpoint {
    private static var url: URL { PilotPaths.support.deletingLastPathComponent().appendingPathComponent("watch-erase.json") }

    static func load() throws -> Self? { try load(from: url) }

    func save() throws { try save(to: Self.url) }
}

extension WatchTracker {
    /// Keep recording and transfers idle until a pending erase can be ruled out.
    func prepareForLaunch() -> Bool {
        guard eraseTask == nil else { return false }
        do {
            eraseCheckpoint = try WatchEraseCheckpoint.load()
            erasing = false
            return true
        } catch {
            erasing = true
            return false
        }
    }

    func erase(_ request: WatchErase) async -> WatchErase.Receipt? {
        while case let (id, task)? = eraseTask {
            let result = await task.value
            if id == request.id { return result }
        }
        // A locked or damaged checkpoint is not proof that a command is new.
        do { eraseCheckpoint = try WatchEraseCheckpoint.load() } catch { return nil }
        switch eraseCheckpoint?.decision(for: request) {
        case .reply(let receipt): return receipt
        case .superseded: return nil
        case .erase, nil: break
        }
        let task = Task { await performErase(request) }
        eraseTask = (request.id, task)
        return await task.value
    }

    private func performErase(_ request: WatchErase) async -> WatchErase.Receipt? {
        defer { eraseTask = nil }
        var checkpoint = WatchEraseCheckpoint(request: request, after: eraseCheckpoint)
        // Keep the phone's request pending if the Watch cannot checkpoint it safely.
        do { try checkpoint.save() } catch { return nil }
        eraseCheckpoint = checkpoint
        erasing = true
        link.stopTrafficForErase()
        location.apply(.none)
        motion.stop()
        ticker?.cancel()
        ticker = nil
        presenceTimer?.cancel()
        presenceTimer = nil
        deadManScheduled = nil

        await chain?.value
        await recordingCheckUpdate?.value
        await reArmNotice?.value
        chain = nil
        recordingCheckUpdate = nil
        queue = nil
        log.stopWriting()
        clearMemoryAfterErase()

        let centre = UNUserNotificationCenter.current()
        centre.removeAllPendingNotificationRequests()
        centre.removeAllDeliveredNotifications()
        if let bundle = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: bundle) }
        UserDefaults(suiteName: ComplicationMirror.suite)?.removePersistentDomain(forName: ComplicationMirror.suite)
        WatchStatusModel.shared.clearHandover()
        WidgetCenter.shared.reloadAllTimelines()
        do {
            try Self.removeWatchFiles()
            let receipt = checkpoint.complete()
            try checkpoint.save()
            eraseCheckpoint = checkpoint
            log = JSONLinesDiagnosticsLog(directory: TrackerPaths.diagnostics, identity: log.identity)
            erasing = false
            link.resumeTrafficAfterErase()
            started = false
            return receipt
        } catch {
            // Stay idle and keep the command pending until the phone retries it.
            return nil
        }
    }

    private func clearMemoryAfterErase() {
        snapshot = TrackerSnapshot()
        stateLoadPending = false
        queueOpenFailing = false
        unpersisted = []
        persistFailing = false
        persistRetryQueued = false
        spacing.reset()
        pendingLogExports = []
        syncThrottle = WatchSyncThrottle()
        unsentPing = nil
        fixSummary = FixSummary()
        deadManCleared = true
        lastFix = nil
        logExportStatus = nil
        pendingPoints = 0
        unacknowledgedSeqs = []
        unacknowledgedPoints = 0
    }

    private static func removeWatchFiles() throws {
        let manager = FileManager.default
        let files = [PilotPaths.support] + manager.urls(for: .documentDirectory, in: .userDomainMask)
        var failure: (any Error)?
        for url in files {
            do { try manager.removeItem(at: url) } catch CocoaError.fileNoSuchFile { continue } catch { failure = error }
        }
        if let failure { throw failure }
    }
}
