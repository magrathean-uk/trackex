import Foundation

/// The setup statistic's wait for the saved days. The count is written only while nothing has ended that wait: a write
/// after Reset Trackex has erased the usage folder would bring the folder back.
@MainActor
final class SetupCount {
    private var waiting: Task<Void, Never>?

    /// Runs `write` with what `days` answers, unless `stop` came first; a newer count replaces one still waiting.
    func record(days: @escaping @Sendable () async -> Int?, write: @escaping @MainActor (Int?) -> Void) {
        waiting?.cancel()
        waiting = Task {
            let count = await days()
            // On the main actor from here to the end of `write`, as `stop` is, so nothing comes between the two.
            guard !Task.isCancelled else { return }
            write(count)
        }
    }

    /// Does not wait for the lookup, which may take long: its answer is dropped.
    func stop() {
        waiting?.cancel()
        waiting = nil
    }
}

/// Before the crash backend, development builds kept MetricKit payloads in Application Support. Nothing reads them any
/// more, so they are deleted once.
enum RetiredCrashStore {
    static let folder = "CrashDiagnostics"
    static let removedKey = "magrathean.telemetry.retiredCrashStoreRemoved"

    /// Notes that it is done once the folder is gone or was never there; after any other failure the next launch tries
    /// again.
    static func remove(from support: URL, defaults: UserDefaults, manager: FileManager = .default) {
        guard !defaults.bool(forKey: removedKey) else { return }
        do {
            try manager.removeItem(at: support.appendingPathComponent(folder, isDirectory: true))
        } catch CocoaError.fileNoSuchFile {
            // Never there, or removed by an earlier build that did not note it.
        } catch {
            return
        }
        defaults.set(true, forKey: removedKey)
    }
}
