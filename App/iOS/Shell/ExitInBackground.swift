import Foundation

/// "Exit in background" (question 9): an OS-style termination while the app is not in front. Arming does nothing
/// visible; once the app has entered the background it records the event and, after `delay`, ends the process
/// without any cleanup (`SIGKILL`, as the OS does), unless the app returns to the foreground first.
@MainActor
final class ExitInBackground {
    private(set) var isArmed = false
    private var pending: Task<Void, Never>?
    private let delay: Duration
    private let record: @MainActor () -> Void
    private let terminate: @Sendable () -> Void

    init(delay: Duration = .seconds(3), record: @escaping @MainActor () -> Void, terminate: @escaping @Sendable () -> Void) {
        self.delay = delay
        self.record = record
        self.terminate = terminate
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
        pending = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.isArmed else { return }
            self.record()
            terminate()
        }
    }

    func appDidBecomeActive() {
        pending?.cancel()
        pending = nil
    }
}
