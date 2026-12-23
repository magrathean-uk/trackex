import Foundation

/// When the pending "Check Trackex recording" notification is moved forward or withdrawn. It is there for the case
/// that the app ends during a recording, so only a sign that this process records may move it: a location fix, or a
/// recording that starts here. A launch that finds a stored recording has no such sign yet. Every tick of a
/// background launch would otherwise move or withdraw the one warning made for the interruption it follows.
public struct RecordingCheck: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        case schedule
        case withdraw
        case leave
    }

    /// How often a running recording moves the notification forward.
    static let refresh: TimeInterval = 5 * 60

    /// When the notification was last scheduled by this process; nil while it needs none.
    public private(set) var scheduled: Date?
    private var foundRecording = false
    private var lastSign: Date?
    private var withdrawn = false

    public init() {}

    /// At launch: whether the stored state says that a recording was running.
    public mutating func launched(recording: Bool) { foundRecording = recording }

    /// This process received a fix or started a recording.
    public mutating func recorded(at now: Date) { lastSign = now }

    /// The recording found at launch may have been interrupted: no fix has arrived since, and it is still wanted or the
    /// owner has not opened the app.
    public func mayBeInterrupted(recording: Bool, opened: Bool) -> Bool {
        foundRecording && lastSign == nil && (recording || !opened)
    }

    /// The step for the state now: `recording` while the notification is needed, `opened` once this process has been in
    /// the foreground.
    public mutating func step(recording: Bool, opened: Bool, at now: Date) -> Step {
        if mayBeInterrupted(recording: recording, opened: opened) { return .leave }
        guard recording else {
            guard scheduled != nil || !withdrawn else { return .leave }
            scheduled = nil
            withdrawn = true
            return .withdraw
        }
        guard let lastSign else { return .leave }
        if let scheduled, lastSign <= scheduled || now.timeIntervalSince(scheduled) < Self.refresh { return .leave }
        scheduled = now
        return .schedule
    }
}
