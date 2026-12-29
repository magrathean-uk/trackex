import Foundation
import TrackexCore
import TrackexTracking
import UIKit

/// Why the history could not be opened, as the screen and the log name it: the error's domain and code only.
struct StoreOpenFailure: Equatable {
    let code: String
    /// SQLite says that the file is damaged (`SQLITE_CORRUPT`) or not a database (`SQLITE_NOTADB`), so opening it again
    /// cannot help. A full disk, or a phone not unlocked since it started, gives other codes.
    let isDamaged: Bool

    init(_ error: any Error) {
        // Only a damaged history is set aside, so an unfinished move keeps that screen's choices, Reset among them.
        if let unfinished = error as? DamagedHistory.Unfinished {
            code = ResetLog.code(unfinished.underlying)
            isDamaged = true
            return
        }
        code = ResetLog.code(error)
        // The database library's own domain, whose codes are SQLite's extended ones: the low byte is the primary code.
        let bridged = error as NSError
        isDamaged = bridged.domain == "GRDB.DatabaseError" && [11, 26].contains(bridged.code & 0xFF)
    }
}

/// The errors of failed opens, one line each: the diagnostic log exists only once the store is open. It lies beside the
/// store and takes the same protection, so before the first unlock, when every open fails, nothing is written.
struct StoreOpenLog: Sendable {
    static let maxLines = 50

    let url: URL?

    func append(_ code: String, at time: Date = Date()) {
        guard let url else { return }
        let kept = (lines + ["\(time.ISO8601Format()) \(code)"]).suffix(Self.maxLines)
        // The disk may be full, which is why the open failed: the older lines then stay.
        try? Data(kept.joined(separator: "\n").utf8)
            .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? AppServices.excludeFromBackup(url)
    }

    /// The lines so far, oldest first; the file goes.
    func take() -> [String] {
        let taken = lines
        if let url { try? FileManager.default.removeItem(at: url) }
        return taken
    }

    private var lines: [String] {
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }
}

/// What the launcher does about an open that failed. Location is held in memory meanwhile and is lost with the process,
/// so a failure in the background, where nobody sees the screen, also posts one alert.
@MainActor
struct StoreOpenWatch {
    /// The folder of the store; nil in tests that do not look at it.
    let folder: URL?
    private let alert: StoreOpenAlert?
    private let requests = Requests()
    private let isInBackground: @MainActor () -> Bool

    init(
        folder: URL? = nil, alert: StoreOpenAlert? = nil,
        isInBackground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .background }
    ) {
        self.folder = folder
        self.alert = alert
        self.isInBackground = isInBackground
    }

    static var live: StoreOpenWatch {
        StoreOpenWatch(folder: AppServices.supportDirectory(), alert: StoreOpenAlert(centre: UserNotificationsWatchdogCentre()))
    }

    private var log: StoreOpenLog { StoreOpenLog(url: folder?.appendingPathComponent("store-open-errors.txt")) }

    /// `retries` when another open follows at once, which then decides about the alert.
    func failed(_ error: any Error, retries: Bool) -> StoreOpenFailure {
        let failure = StoreOpenFailure(error)
        log.append(failure.code)
        if !retries, let alert, isInBackground(), isUnlockedOnce { requests.add { await alert.schedule() } }
        return failure
    }

    func opened(log diagnostics: any DiagnosticsLog) {
        for line in log.take() {
            diagnostics.record(DiagnosticsEvent(kind: .session, fields: [
                "event": .string("store_open_failed"), "error": .string(line)
            ]))
        }
        guard let alert else { return }
        requests.add { await alert.remove() }
    }

    /// Waits for the notification requests made so far (tests).
    func settled() async { await requests.last?.value }

    /// Each request waits for the one before, as in `HubAlerts`: the removal of an open that succeeded must not
    /// overtake the add of the one that failed, or the warning would stay.
    @MainActor
    private final class Requests {
        private(set) var last: Task<Void, Never>?

        func add<Answer: Sendable>(_ request: @escaping @Sendable () async -> Answer) {
            let before = last
            last = Task {
                await before?.value
                _ = await request()
            }
        }
    }

    /// Before the first unlock after a restart the store file cannot be read, which is no fault: it opens at the unlock.
    private var isUnlockedOnce: Bool {
        guard let folder, let file = try? FileHandle(forReadingFrom: DamagedHistory.file(in: folder)) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 1)) != nil
    }
}
