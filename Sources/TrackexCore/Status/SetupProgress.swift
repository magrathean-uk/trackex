import Foundation

// Setup progress that is shown only when it is confirmed (#290): the connection check's lifecycle, the start
// of the Health import, what the outbox actually holds, and the words for the step that failed. All pure or
// closure-driven, so each outcome is tested without a view.

// MARK: Connection check

/// Which pairing a check result belongs to: the device, hub address and pinned certificate. A renewed bearer
/// is the same pairing; a replaced or removed one is not.
public struct PairingIdentity: Hashable, Sendable {
    public let deviceID: UUID
    public let hubURL: URL
    public let tlsPin: String

    public init(deviceID: UUID, hubURL: URL, tlsPin: String) {
        self.deviceID = deviceID
        self.hubURL = hubURL
        self.tlsPin = tlsPin
    }

    /// Nil when unpaired or not yet known.
    public init?(_ state: PairingState?) {
        guard case let .paired(credential)? = state else { return nil }
        self.init(deviceID: credential.deviceID, hubURL: credential.hubURL, tlsPin: credential.tlsPin)
    }
}

/// A finished result and when it was reached, bound to the pairing it was reached for. It reads back only
/// while that pairing is still the current one, so a result from before an unpair or replacement is never
/// shown and a late reply cannot be applied to a new hub.
public struct PairingBound<Value: Equatable & Sendable>: Equatable, Sendable {
    public let pairing: PairingIdentity
    public let value: Value
    public let at: Date

    public init(pairing: PairingIdentity, value: Value, at: Date) {
        self.pairing = pairing
        self.value = value
        self.at = at
    }

    public func current(for pairing: PairingIdentity?) -> Self? {
        pairing == self.pairing ? self : nil
    }
}

/// How a connection check stands. A cancelled check goes back to `idle`; only `passed` is a success.
public enum CheckRunPhase: Equatable, Sendable {
    case idle, running, passed, failed
}

/// The page's heading for a check: a tick and a success title only once every step passed.
public enum ConnectionHeading {
    public static func symbol(_ phase: CheckRunPhase) -> String {
        switch phase {
        case .passed: "checkmark.circle.fill"
        case .running: "arrow.triangle.2.circlepath"
        case .idle: "network"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    public static func title(_ phase: CheckRunPhase) -> String {
        switch phase {
        case .passed: "Connection confirmed"
        case .running: "Checking the connection"
        case .idle: "Connection not checked"
        case .failed: "Connection failed"
        }
    }
}

// MARK: Health import start

/// How the start of the first-run Health import ended. Only `started` and `finishedQuickly` let setup move on.
public enum HealthImportStartOutcome: Equatable, Sendable {
    /// No preview was ready (nothing to import, cancelled, locked, or an error): nothing started.
    case noPreview
    /// The import is running; it carries on in the background.
    case started
    /// The import ran and was over before the wait ended (a short run).
    case finishedQuickly
    /// The import has not reported running within the wait but its start is still going.
    case slowStart
    /// The start returned without running anything (zones not ready, another import, sample data).
    case refused
    /// The page went away while waiting.
    case cancelled

    public var movesOn: Bool { self == .started || self == .finishedQuickly }
}

public enum HealthImportStart {
    /// How long to wait for the import to report running.
    public static let startTimeout: Duration = .seconds(2)
    public static let pollInterval: Duration = .milliseconds(50)

    private final class Flag: @unchecked Sendable {
        @MainActor var value = false
    }

    /// Prepares a preview, confirms it and waits a bounded time for the import to start. A timeout is a slow
    /// start, not a success: the confirm carries on and the caller says so.
    @MainActor
    public static func run(
        prepare: @MainActor () async -> Void, previewReady: @MainActor () -> Bool,
        confirm: @escaping @MainActor () async -> Void, importRunning: @MainActor () -> Bool,
        timeout: Duration = startTimeout, poll: Duration = pollInterval
    ) async -> HealthImportStartOutcome {
        await prepare()
        guard previewReady() else { return .noPreview }
        let done = Flag()
        Task { @MainActor in
            await confirm()
            done.value = true
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled, !importRunning(), !done.value, clock.now < deadline {
            try? await Task.sleep(for: poll)
        }
        if importRunning() { return .started }
        if Task.isCancelled { return .cancelled }
        if done.value { return previewReady() ? .refused : .finishedQuickly }
        return .slowStart
    }

    /// The note for an outcome that does not move on; nil for the ones that do (and for `noPreview`, whose
    /// reason is the import model's own note).
    public static func note(_ outcome: HealthImportStartOutcome) -> String? {
        switch outcome {
        case .slowStart: "The Health import is slow to start. Continue shows here once it is running."
        case .refused: "The Health import did not start. Check the notes above, then try again."
        case .noPreview, .started, .finishedQuickly, .cancelled: nil
        }
    }

    /// What the compact offer does, in words: the action starts the import, and what follows.
    public static let explanation = "Allow Health and Import asks for access and starts importing your workout routes. "
        + "It carries on in the background once you continue. After that, new routes are imported as Health reports them."
}

// MARK: Outbox readiness

/// What the setup readiness step may say about the outbox. An unreadable queue is not an empty one.
public enum OutboxReadiness: Equatable, Sendable {
    case unknown
    case empty
    case waiting(points: Int, operations: Int)
    case refused(points: Int, operations: Int)

    public init(_ status: OutboxStatus?) {
        guard let status else {
            self = .unknown
            return
        }
        if status.quarantinedPoints > 0 || status.quarantinedOperations > 0 {
            self = .refused(points: status.quarantinedPoints, operations: status.quarantinedOperations)
        } else if status.pendingPoints > 0 || status.queuedOperations > 0 {
            self = .waiting(points: status.pendingPoints, operations: status.queuedOperations)
        } else {
            self = .empty
        }
    }

    /// The failure cause for the stage after a drain; nil when it is genuinely empty.
    public var failureCause: String? {
        switch self {
        case .empty: nil
        case .unknown: "This iPhone could not read its upload queue"
        case .waiting: "The hub did not take them yet"
        case let .refused(points, _):
            points > 0 ? "The hub refused \(points == 1 ? "1 point" : "\(points.formatted()) points")" : "The hub refused an upload"
        }
    }
}

// MARK: Failed step

public enum SetupStageKind: Equatable, Sendable {
    case history, health, outbox, tiles
}

/// The page's words for the step that failed, and only claims background work that does continue: waiting
/// points keep sending, a Health import that is running carries on, and nothing else is promised.
public enum SetupFailureText {
    public static func heading(_ stage: SetupStageKind) -> String {
        switch stage {
        case .history: "History not read"
        case .health: "Health import paused"
        case .outbox: "Points not sent"
        case .tiles: "Map tiles not refreshed"
        }
    }

    public static func message(_ stage: SetupStageKind) -> String {
        switch stage {
        case .history: "Trackex could not read your history from the hub. Try again, or continue with the history saved on this iPhone."
        case .health: "Your saved routes are available. Try again, or continue without the import."
        case .outbox: "Waiting points stay on this iPhone and are sent when the hub can take them. Try again, or continue."
        case .tiles: "The map still works. Try again, or continue."
        }
    }

    /// While a step runs long: what still happens if the person continues.
    public static func longWait(_ stage: SetupStageKind) -> String {
        switch stage {
        case .history: "Reading history is taking longer than usual. You can continue: the map loads history when it opens."
        case .health: "The Health import is taking longer than usual. It carries on in the background."
        case .outbox: "Sending is taking longer than usual. You can continue: waiting points keep sending in the background."
        case .tiles: "Refreshing map tiles is taking longer than usual. You can continue."
        }
    }
}
