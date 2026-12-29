import Foundation

/// What reaches the tracker while its state file exists but cannot be read (before the first unlock after a restart).
/// The stored state replaces the fresh one as soon as it is read, so a zone list or a press applied before that would
/// be lost. They wait here instead and are applied to the stored state, the context first.
public struct DeferredTrackerInput: Equatable, Sendable {
    /// A control the owner used.
    public enum Control: Equatable, Sendable {
        /// The one press that arms or re-arms.
        case press
        case stop
        /// The re-arm notification of this episode was tapped.
        case reArmNotice(episodeID: String)
        /// The complication was tapped; its link names the state the face showed.
        case complication(URL)
    }

    /// The body of a phone context. A phone context is whole, so only the newest one counts.
    public struct Context: Equatable, Sendable {
        public let body: Data
        public let atLaunch: Bool
    }

    public private(set) var context: Context?
    /// In the order they were used.
    public private(set) var controls: [Control] = []

    public init() {}

    public mutating func add(context body: Data, atLaunch: Bool) {
        context = Context(body: body, atLaunch: atLaunch)
    }

    public mutating func add(_ control: Control) {
        if controls.last != control { controls.append(control) }
    }

    /// Hands over what waited and forgets it.
    public mutating func take() -> DeferredTrackerInput {
        defer { self = DeferredTrackerInput() }
        return self
    }
}
