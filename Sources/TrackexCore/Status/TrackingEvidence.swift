import Foundation

/// What the phone has actually seen from its tracking engine, and the live state Settings can honestly show
/// from it (#286). Time is never read here: every call carries it, so a test moves the clock by hand.
///
/// "Recording" needs a stored point since the engine last started. A usable fix that stored nothing (an open
/// stay stores nothing within its radius) is a fix, not a saved point. A restart that gets no fix within its
/// wait is `restartStalled`; a quiet zone, a filtered fix or no new movement alone never is.
public struct TrackingEvidence: Equatable, Sendable {
    /// Where a restart (Fix or a notification tap) stands.
    public enum Recovery: Equatable, Sendable {
        case none
        case restarting(since: Date)
        case stalled(since: Date)
    }

    /// The live state, current action first.
    public enum Live: Equatable, Sendable {
        /// The engine is idle: never started, stopped, or its stream ended.
        case notRunning
        /// A restart was asked for and no fix has arrived since.
        case starting
        /// The engine runs and has had no usable fix since it started.
        case waitingForFix
        /// A usable fix arrived since the start but nothing has been saved since.
        case fixReceived(fixAt: Date)
        /// A point was saved since the engine started.
        case recording(savedAt: Date)
        /// A restart got no usable fix within its wait.
        case restartStalled
    }

    /// The newest usable fix and the newest saved phone point, whenever they happened.
    public private(set) var lastUsableFixAt: Date?
    public private(set) var lastSavedAt: Date?
    public private(set) var recovery: Recovery = .none
    /// When the engine last started or restarted; fixes and saves before it are not evidence of this run.
    public private(set) var runStartedAt: Date?

    public init() {}

    /// The engine began a run (first start, or a restart that opened a new stream).
    public mutating func engineStarted(at date: Date) {
        runStartedAt = date
    }

    /// The engine went idle. A stopped engine keeps no positive state and no restart in progress, and a later
    /// start shows only evidence from after this.
    public mutating func engineStopped(at date: Date) {
        runStartedAt = date
        recovery = .none
    }

    /// Fix or a notification tap asked for a restart.
    public mutating func recoveryBegan(at date: Date) {
        recovery = .restarting(since: date)
        runStartedAt = date
    }

    /// The restart cannot run at all (blocked, or Location stands in the way).
    public mutating func recoveryRefused(at date: Date) {
        recovery = .stalled(since: date)
        runStartedAt = date
    }

    /// The restart's wait ended. Only a restart that is still waiting stalls; a fix that arrived first wins.
    public mutating func recoveryWaitEnded() {
        guard case let .restarting(since) = recovery else { return }
        recovery = .stalled(since: since)
    }

    public mutating func usableFix(at date: Date) {
        lastUsableFixAt = date
        if case .none = recovery {} else { recovery = .none }
    }

    public mutating func pointSaved(at date: Date) {
        lastSavedAt = date
    }

    /// The live state. `engineRunning` is read from the engine itself, so a stopped engine never keeps a
    /// positive state from older evidence.
    public func live(engineRunning: Bool) -> Live {
        if case .stalled = recovery { return .restartStalled }
        // A restart asked for is progress even while the engine is still idle (it may be held for zones).
        if case .restarting = recovery { return .starting }
        guard engineRunning else { return .notRunning }
        // With no start seen, all evidence is from this process's run.
        return Self.state(fixAt: lastUsableFixAt, savedAt: lastSavedAt, since: runStartedAt)
    }

    private static func state(fixAt: Date?, savedAt: Date?, since start: Date?) -> Live {
        func current(_ date: Date?) -> Date? {
            guard let date else { return nil }
            guard let start else { return date }
            return date >= start ? date : nil
        }
        if let saved = current(savedAt) { return .recording(savedAt: saved) }
        if let fix = current(fixAt) { return .fixReceived(fixAt: fix) }
        return .waitingForFix
    }
}

/// The words for each live state. Times are labelled by what they are: a saved point or a fix.
public enum TrackingLiveText {
    public static func title(_ live: TrackingEvidence.Live) -> String {
        switch live {
        case .notRunning: "Not started"
        case .starting: "Starting"
        case .waitingForFix: "Waiting for a location"
        case .fixReceived: "Location received"
        case .recording: "Recording"
        case .restartStalled: "No location received"
        }
    }

    /// The line under the title; `lastSaved` is the newest saved point whenever it was.
    public static func detail(
        _ live: TrackingEvidence.Live, lastSaved: Date? = nil, now: Date = .now, calendar: Calendar = .current
    ) -> String? {
        switch live {
        case .notRunning:
            return "Tracking has not started on this iPhone."
        case .starting:
            return "Restarting tracking. This can take up to half a minute."
        case .waitingForFix:
            return savedLine(lastSaved, now: now, calendar: calendar).map { "No location yet. \($0)" }
                ?? "No location has arrived yet. Nothing is saved until one does."
        case let .fixReceived(fixAt):
            return "Last fix \(moment(fixAt, now: now, calendar: calendar)). No point saved yet."
        case let .recording(savedAt):
            return "Last saved \(moment(savedAt, now: now, calendar: calendar))"
        case .restartStalled:
            return "Tracking restarted but no location arrived. Try Fix again, or check Location in Settings."
        }
    }

    private static func savedLine(_ date: Date?, now: Date, calendar: Calendar) -> String? {
        date.map { "Last saved \(moment($0, now: now, calendar: calendar))." }
    }

    /// "9:38" today, otherwise the short date and time.
    static func moment(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// True for the states that show a positive, live indicator. Only a saved point earns it.
    public static func isPositive(_ live: TrackingEvidence.Live) -> Bool {
        if case .recording = live { return true }
        return false
    }
}
