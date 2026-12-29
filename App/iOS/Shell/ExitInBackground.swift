import Foundation

/// "Exit in background" (question 9): an OS-style termination while the app is not in front. Arming does nothing
/// visible; once the app has entered the background it records the event and, after `delay`, ends the process
/// without any cleanup (`SIGKILL`, as the OS does), unless the app returns to the foreground first. A return that
/// stops at inactive cancels nothing, so the end of the delay also checks that the app is still in the background.
@MainActor
final class ExitInBackground {
    private(set) var isArmed = false
    private var pending: Task<Void, Never>?
    private let delay: Duration
    private let record: @MainActor () -> Void
    private let terminate: @Sendable () -> Void
    private let inBackground: @MainActor () -> Bool
    private let wait: @Sendable (Duration) async throws -> Void

    init(
        delay: Duration = .seconds(3), record: @escaping @MainActor () -> Void, terminate: @escaping @Sendable () -> Void,
        inBackground: @escaping @MainActor () -> Bool = { true },
        wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.delay = delay
        self.record = record
        self.terminate = terminate
        self.inBackground = inBackground
        self.wait = wait
    }

    func arm() { isArmed = true }

    func disarm() {
        isArmed = false
        pending?.cancel()
        pending = nil
    }

    func appDidEnterBackground() {
        guard isArmed, pending == nil else { return }
        let delay = delay
        let terminate = terminate
        let wait = wait
        pending = Task { [weak self] in
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, let self, self.isArmed else { return }
            guard self.inBackground() else {
                // Interrupted on the way to the foreground: the next entry into the background starts again.
                self.pending = nil
                return
            }
            self.record()
            terminate()
        }
    }

    func appDidBecomeActive() {
        pending?.cancel()
        pending = nil
    }
}
