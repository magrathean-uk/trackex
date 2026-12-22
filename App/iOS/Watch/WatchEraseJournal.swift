import Foundation
import TrackexWatchSync

/// Only reset delivery metadata lives outside the data being erased. It survives killing the phone app
/// mid-reset and keeps queued traffic from before the erase out of the new store.
final class WatchEraseJournal: @unchecked Sendable {
    static let didResolve = Notification.Name("trackex.watch.eraseResolved")

    private struct State: Codable {
        var request: WatchErase
        var receipt: WatchErase.Receipt?
    }

    static let shared = WatchEraseJournal(url: AppServices.supportDirectory().deletingLastPathComponent()
        .appendingPathComponent("watch-erase.json"))

    private let url: URL
    private let lock = NSLock()

    init(url: URL) { self.url = url }

    func queue(_ request: WatchErase) throws {
        try lock.withLock {
            let previous = try read()
            if let previous {
                guard previous.request.id != request.id,
                      previous.request.supersededIDs?.contains(request.id) != true else { return }
                if previous.receipt == nil {
                    try write(State(request: request.superseding(previous.request)))
                    return
                }
            }
            try write(State(request: request))
        }
    }

    func pending() -> WatchErase? {
        lock.withLock {
            guard let state = try? read(), state.receipt == nil else { return nil }
            return state.request
        }
    }

    func completed(_ request: WatchErase) -> Bool {
        lock.withLock { (try? read()?.receipt?.id) == request.id }
    }

    func acknowledge(_ receipt: WatchErase.Receipt) throws {
        try lock.withLock {
            guard var state = try read(), state.request.id == receipt.id, state.receipt == nil else { return }
            state.receipt = receipt
            try write(state)
        }
    }

    /// A successful activation confirmed that there is no companion app to erase.
    func discardPending() throws {
        try lock.withLock {
            guard let state = try read(), state.receipt == nil else { return }
            try FileManager.default.removeItem(at: url)
        }
    }

    func allowsTraffic(sentAt: Date?) -> Bool {
        lock.withLock {
            do {
                guard let state = try read() else { return true }
                return state.receipt?.allowsTraffic(sentAt: sentAt) ?? false
            } catch { return false }
        }
    }

    private func read() throws -> State? {
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func write(_ state: State) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? AppServices.excludeFromBackup(url)
    }
}
